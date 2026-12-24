// macrdp: what one app plays. See appaudio.h.

#import "appaudio.h"

#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <math.h>

#include "log.h"

#define RATE 48000
#define SILENCE_FRAMES (RATE / 2)

@interface MRDPAppAudio () <SCStreamOutput, SCStreamDelegate>
@end

@implementation MRDPAppAudio
{
	pid_t _pid;
	void (^_onSound)(const int16_t*, size_t);
	dispatch_queue_t _queue;
	SCStream* _stream;
	BOOL _stopped;
	id _launches;
	int _tries;
	size_t _silent;
	NSMutableData* _samples;
}

- (instancetype)initWithProcess:(pid_t)pid onSound:(void (^)(const int16_t*, size_t))onSound
{
	if (!(self = [super init]))
		return nil;
	_pid = pid;
	_onSound = [onSound copy];
	_tries = 5;
	_silent = SILENCE_FRAMES;
	_samples = [NSMutableData data];
	_queue = dispatch_queue_create("macrdp.app.sound", DISPATCH_QUEUE_SERIAL);
	return self;
}

- (void)start
{
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:NO
	                                             completionHandler:^(SCShareableContent* content, NSError* error) {
		                                             dispatch_async(self->_queue, ^{
			                                             [self startWith:content error:error];
		                                             });
	                                             }];
}

// Queue.
- (void)startWith:(SCShareableContent*)content error:(NSError*)error
{
	if (_stopped || _stream)
		return;
	SCRunningApplication* app = nil;
	for (SCRunningApplication* a in content.applications)
		if (a.processID == _pid)
			app = a;
	SCDisplay* display = content.displays.firstObject;
	if (!app || !display)
		return [self again:error];
	SCContentFilter* filter = [self filterOf:content];
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.capturesAudio = YES;
	c.sampleRate = RATE;
	c.channelCount = 2;
	c.excludesCurrentProcessAudio = YES;
	// The picture comes from windowstream.m: as little of one here as can be.
	c.width = 2;
	c.height = 2;
	c.minimumFrameInterval = CMTimeMake(10, 1);
	SCStream* stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:self];
	NSError* failed = nil;
	if (![stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_queue error:&failed])
		return [self again:failed];
	_stream = stream;
	if (!_launches)
	{
		__weak MRDPAppAudio* weak = self;
		_launches = [NSWorkspace.sharedWorkspace.notificationCenter
		    addObserverForName:NSWorkspaceDidLaunchApplicationNotification
		                object:nil
		                 queue:nil
		            usingBlock:^(NSNotification* n) {
			            [weak othersChanged];
		            }];
	}
	[stream startCaptureWithCompletionHandler:^(NSError* e) {
		if (e)
			dispatch_async(self->_queue, ^{
				self->_stream = nil;
				[self again:e];
			});
	}];
}

// Everything but the other apps. A stream of just the one would make macOS
// put its sharing badge on all of the app's windows.
- (SCContentFilter*)filterOf:(SCShareableContent*)content
{
	NSMutableArray* others = [NSMutableArray array];
	for (SCRunningApplication* a in content.applications)
		if (a.processID != _pid)
			[others addObject:a];
	return [[SCContentFilter alloc] initWithDisplay:content.displays.firstObject
	                          excludingApplications:others
	                               exceptingWindows:@[]];
}

// Any thread: another app opened.
- (void)othersChanged
{
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO
	                                           onScreenWindowsOnly:NO
	                                             completionHandler:^(SCShareableContent* content, NSError* error) {
		                                             dispatch_async(self->_queue, ^{
			                                             if (self->_stream && content.displays.count)
				                                             [self->_stream updateContentFilter:[self filterOf:content]
				                                                              completionHandler:^(NSError* e){
				                                                              }];
		                                             });
	                                             }];
}

// Queue.
- (void)again:(NSError*)error
{
	if (_stopped || _tries-- <= 0)
	{
		if (!_stopped)
			MRDP_INFO("no sound from process %d: %s", _pid, error.localizedDescription.UTF8String ?: "it is not listed");
		return;
	}
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), _queue, ^{
		[self start];
	});
}

- (void)stream:(SCStream*)stream didStopWithError:(NSError*)error
{
	dispatch_async(_queue, ^{
		if (self->_stream != stream)
			return;
		self->_stream = nil;
		[self again:error];
	});
}

- (void)stream:(SCStream*)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeAudio || _stopped)
		return;
	CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
	const AudioStreamBasicDescription* d = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
	const size_t frames = (size_t)CMSampleBufferGetNumSamples(sample);
	if (!d || !frames || d->mFormatID != kAudioFormatLinearPCM || !(d->mFormatFlags & kAudioFormatFlagIsFloat) ||
	    d->mBitsPerChannel != 32)
		return;
	struct
	{
		AudioBufferList list;
		AudioBuffer more[7];
	} buffers;
	CMBlockBufferRef block = NULL;
	if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, &buffers.list, sizeof(buffers), NULL, NULL,
	                                                            kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
	                                                            &block) != noErr)
		return;
	const BOOL apart = (d->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
	const float* left = buffers.list.mBuffers[0].mData;
	const float* right = apart && buffers.list.mNumberBuffers > 1 ? buffers.list.mBuffers[1].mData : left;
	const size_t step = apart ? 1 : d->mChannelsPerFrame;
	if (!apart && d->mChannelsPerFrame > 1)
		right = left + 1;
	if (left && right && buffers.list.mBuffers[0].mDataByteSize >= frames * step * sizeof(float))
	{
		_samples.length = frames * 4;
		int16_t* out = _samples.mutableBytes;
		BOOL silent = YES;
		for (size_t i = 0; i < frames; i++)
		{
			const float l = left[i * step], r = right[i * step];
			silent = silent && fabsf(l) < 1e-5f && fabsf(r) < 1e-5f;
			out[i * 2] = (int16_t)lrintf(fmaxf(-1, fminf(1, l)) * 32767);
			out[i * 2 + 1] = (int16_t)lrintf(fmaxf(-1, fminf(1, r)) * 32767);
		}
		_silent = silent ? _silent + frames : 0;
		if (_silent < SILENCE_FRAMES)
			_onSound(out, frames);
	}
	if (block)
		CFRelease(block);
}

- (void)stop
{
	dispatch_async(_queue, ^{
		self->_stopped = YES;
		if (self->_launches)
			[NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self->_launches];
		self->_launches = nil;
		[self->_stream stopCaptureWithCompletionHandler:^(NSError* e){
		                                         }];
		self->_stream = nil;
	});
}

@end
