// macrdp: what one app plays. See appaudio.h.

#import "appaudio.h"

#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <math.h>

#include "log.h"
#import "windowstream.h"

#define RATE 48000
#define SILENCE_FRAMES (RATE / 2)

@interface MRDPAppAudio () <SCStreamOutput, SCStreamDelegate>
@end

@implementation MRDPAppAudio
{
	pid_t _pid;
	CGDirectDisplayID _display;
	void (^_onSound)(const int16_t*, size_t);
	dispatch_queue_t _queue;
	SCStream* _stream;
	BOOL _stopped;
	BOOL _heard;
	int _tries;
	size_t _silent;
	NSMutableData* _samples;
}

- (instancetype)initWithProcess:(pid_t)pid display:(CGDirectDisplayID)display onSound:(void (^)(const int16_t*, size_t))onSound
{
	if (!(self = [super init]))
		return nil;
	_pid = pid;
	_display = display;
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
	SCDisplay* display = _display ? nil : content.displays.firstObject;
	for (SCDisplay* d in content.displays)
		if (d.displayID == _display)
			display = d;
	if (!app || !display)
		return [self again:error];
	SCContentFilter* filter = [[SCContentFilter alloc] initWithDisplay:display
	                                             includingApplications:@[ app ]
	                                                  exceptingWindows:@[]];
	SCStreamConfiguration* c = [SCStreamConfiguration new];
	c.capturesAudio = YES;
	c.sampleRate = RATE;
	c.channelCount = 2;
	c.excludesCurrentProcessAudio = YES;
	// The picture comes from windowstream.m: as little of one here as can be.
	c.width = 2;
	c.height = 2;
	SCStream* stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:self];
	NSError* failed = nil;
	if (![stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_queue error:&failed])
		return [self again:failed];
	mrdp_stream_without_badge(stream);
	_stream = stream;
	[stream startCaptureWithCompletionHandler:^(NSError* e) {
		if (e)
			dispatch_async(self->_queue, ^{
				self->_stream = nil;
				[self again:e];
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
	// The size has to be the exact one.
	size_t size = 0;
	CMBlockBufferRef block = NULL;
	if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, &size, NULL, 0, NULL, NULL, 0, NULL) != noErr)
		return;
	AudioBufferList* list = calloc(1, size);
	const OSStatus got = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
	    sample, NULL, list, size, NULL, NULL, kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block);
	if (!_heard)
		MRDP_DBG("sound of process %d: %zu frames, %u channels, flags %x, status %d", _pid, frames, (unsigned)d->mChannelsPerFrame,
		         (unsigned)d->mFormatFlags, (int)got);
	_heard = YES;
	if (got != noErr)
	{
		free(list);
		return;
	}
	const BOOL apart = (d->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
	const float* left = list->mBuffers[0].mData;
	const float* right = apart && list->mNumberBuffers > 1 ? list->mBuffers[1].mData : left;
	const size_t step = apart ? 1 : d->mChannelsPerFrame;
	if (!apart && d->mChannelsPerFrame > 1)
		right = left + 1;
	if (left && right && list->mBuffers[0].mDataByteSize >= frames * step * sizeof(float))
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
		if (!silent && _silent >= SILENCE_FRAMES)
			MRDP_DBG("sound of process %d: it plays, after %.1f s of silence", _pid, (double)_silent / RATE);
		_silent = silent ? _silent + frames : 0;
		if (_silent < SILENCE_FRAMES)
			_onSound(out, frames);
	}
	free(list);
	if (block)
		CFRelease(block);
}

- (void)stop
{
	dispatch_async(_queue, ^{
		self->_stopped = YES;
		[self->_stream stopCaptureWithCompletionHandler:^(NSError* e){
		                                         }];
		self->_stream = nil;
	});
}

@end
