// macrdp: clipboard sharing. See clipboard.h.
//
// The channel is driven from the peer thread (no channel thread of its own),
// so every callback below runs on the peer thread. NSPasteboard is used on
// the main queue only. The peer thread never waits for the main queue while
// the session runs: the main queue may itself be waiting for the peer thread
// (a Mac app pasting the client's text), so the Mac's text is read on the
// main queue when it changes and kept for the peer thread.

#import "clipboard.h"

#import <AppKit/AppKit.h>
#include <stdatomic.h>

#include <freerdp/server/cliprdr.h>
#include <winpr/synch.h>
#include <winpr/user.h>

#include "log.h"

#define MRDP_PASTEBOARD_POLL_NS (200ull * NSEC_PER_MSEC)
// Larger clipboard text is not taken from the client.
#define MRDP_CLIPBOARD_MAX (64u * 1024u * 1024u)
// How long a Mac app pasting the client's text waits for it.
#define MRDP_FETCH_TIMEOUT_NS (3ull * NSEC_PER_SEC)

static void on_main_sync(void (^block)(void))
{
	if ([NSThread isMainThread])
		block();
	else
		dispatch_sync(dispatch_get_main_queue(), block);
}

@interface MRDPClipboard ()
- (NSString*)clientTextFor:(unsigned long)generation;
@end

// The provider of a promise of the client's text. Kept here rather than
// trusting the pasteboard item to keep it, and it does not keep the session
// alive: once the session ends a Mac app pasting gets nothing.
@interface MRDPClientTextPromise : NSObject <NSPasteboardItemDataProvider>
@property(nonatomic, weak) MRDPClipboard* owner;
@property(nonatomic) unsigned long generation;
@end

static MRDPClientTextPromise* g_promise; // main queue only

@implementation MRDPClientTextPromise
- (void)pasteboard:(NSPasteboard*)pasteboard
                  item:(NSPasteboardItem*)item
    provideDataForType:(NSPasteboardType)type
{
	(void)pasteboard;
	if (![type isEqualToString:NSPasteboardTypeString])
		return;
	NSString* text = [self.owner clientTextFor:self.generation];
	if (text)
		[item setString:text forType:NSPasteboardTypeString];
}

- (void)pasteboardFinishedWithDataProvider:(NSPasteboard*)pasteboard
{
	(void)pasteboard;
	if (g_promise == self)
		g_promise = nil;
}
@end

@implementation MRDPClipboard
{
	HANDLE _vcm;
	rdpContext* _context;
	HANDLE _wake;
	CliprdrServerContext* _cliprdr;
	BOOL _open;
	BOOL _clientListSeen;  // the client has announced its clipboard once
	BOOL _requestPending;  // waiting for the client's text
	unsigned long _requests; // data requests sent to the client

	_Atomic(bool) _localChanged;
	_Atomic(bool) _closing;

	// The client's announcements, counted on the peer thread. A Mac app
	// pasting asks for the text of one announcement (_wantGeneration); the
	// peer thread fetches it and keeps it (_clientText, _textGeneration).
	_Atomic(unsigned long) _generation;
	_Atomic(unsigned long) _wantGeneration;
	unsigned long _fetchGeneration; // peer thread: what the pending request is for
	dispatch_semaphore_t _fetched;

	// Guarded by _lock: shared by both threads.
	NSLock* _lock;
	NSString* _localText;      // the Mac's text, read on the main queue
	NSString* _localTypes;     // what the Mac's clipboard holds when not text
	NSString* _clientText;     // the client's text, once fetched
	unsigned long _textGeneration;

	// Main queue only.
	dispatch_source_t _timer;
	NSInteger _seenChangeCount;
	NSInteger _ownChangeCount;  // the change that put the client's promise there
}

- (instancetype)initWithChannelManager:(HANDLE)vcm context:(rdpContext*)context wake:(HANDLE)wake
{
	self = [super init];
	if (!self)
		return nil;
	_vcm = vcm;
	_context = context;
	_wake = wake;
	_ownChangeCount = -1;
	_lock = [NSLock new];
	_fetched = dispatch_semaphore_create(0);
	return self;
}

- (void)dealloc
{
	[self close];
}

- (BOOL)isOpen
{
	return _open;
}

- (HANDLE)eventHandle
{
	return _open ? _cliprdr->GetEventHandle(_cliprdr) : NULL;
}

// ---------------------------------------------------------------------------
// Main queue: watching the Mac's clipboard

- (void)startWatching
{
	on_main_sync(^{
		self->_seenChangeCount = NSPasteboard.generalPasteboard.changeCount;
		[self readLocal];
		__weak MRDPClipboard* weakSelf = self;
		self->_timer =
		    dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
		dispatch_source_set_timer(self->_timer,
		                          dispatch_time(DISPATCH_TIME_NOW, MRDP_PASTEBOARD_POLL_NS),
		                          MRDP_PASTEBOARD_POLL_NS, 20 * NSEC_PER_MSEC);
		dispatch_source_set_event_handler(self->_timer, ^{
			[weakSelf pollPasteboard];
		});
		dispatch_resume(self->_timer);
	});
}

// Main queue: keeps the Mac's text for the peer thread.
- (void)readLocal
{
	NSPasteboard* pb = NSPasteboard.generalPasteboard;
	NSString* text = [pb stringForType:NSPasteboardTypeString];
	NSString* types = text ? nil : [pb.types componentsJoinedByString:@", "];
	[_lock lock];
	_localText = [text copy];
	_localTypes = types;
	[_lock unlock];
}

- (void)pollPasteboard
{
	const NSInteger count = NSPasteboard.generalPasteboard.changeCount;
	if (count == _seenChangeCount)
		return;
	_seenChangeCount = count;
	if (count == _ownChangeCount)
		return;
	[self readLocal];
	atomic_store(&_localChanged, true);
	(void)SetEvent(_wake);
}

- (NSString*)localText
{
	[_lock lock];
	NSString* text = _localText;
	[_lock unlock];
	return text;
}

// Main queue: the client has text to paste. It goes on the Mac's clipboard
// as a promise; nothing is fetched until a Mac app reads it.
- (void)promiseClientText:(unsigned long)generation
{
	if (atomic_load(&_closing))
		return;
	NSPasteboard* pb = NSPasteboard.generalPasteboard;
	MRDPClientTextPromise* promise = [MRDPClientTextPromise new];
	promise.owner = self;
	promise.generation = generation;
	NSPasteboardItem* item = [NSPasteboardItem new];
	if (![item setDataProvider:promise forTypes:@[ NSPasteboardTypeString ]])
		return;
	[pb clearContents];
	if (![pb writeObjects:@[ item ]])
		return;
	g_promise = promise;
	[_lock lock];
	_localText = nil; // the Mac's clipboard now holds the client's text
	_localTypes = nil;
	[_lock unlock];
	// Not a Mac change to send back to the client.
	_ownChangeCount = pb.changeCount;
	_seenChangeCount = _ownChangeCount;
}

// Main queue: a Mac app is reading the client's text. Waits for the peer
// thread to fetch it.
- (NSString*)clientTextFor:(unsigned long)generation
{
	if (atomic_load(&_closing))
		return nil; // the session that offered it has ended
	MRDP_INFO("clipboard: a Mac app is pasting the client's text; fetching it");
	atomic_store(&_wantGeneration, generation);
	(void)SetEvent(_wake);
	const dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, MRDP_FETCH_TIMEOUT_NS);
	NSString* text = nil;
	for (;;)
	{
		[_lock lock];
		const BOOL answered = _textGeneration == generation;
		if (answered)
			text = _clientText;
		[_lock unlock];
		if (answered || atomic_load(&_closing))
			break;
		// Signalled when an answer (or a failure) arrives.
		if (dispatch_semaphore_wait(_fetched, deadline) != 0)
		{
			MRDP_ERR("clipboard: the client did not send its text in time");
			break;
		}
	}
	return text;
}

// ---------------------------------------------------------------------------
// Peer thread: the channel

static MRDPClipboard* clipboard_of(CliprdrServerContext* context)
{
	return (__bridge MRDPClipboard*)context->custom;
}

// Tells the client what the Mac's clipboard holds: text, or nothing it can use.
- (UINT)announceLocal
{
	[_lock lock];
	NSString* text = _localText;
	NSString* types = _localTypes;
	[_lock unlock];
	CLIPRDR_FORMAT format = { .formatId = CF_UNICODETEXT, .formatName = NULL };
	CLIPRDR_FORMAT_LIST list = { 0 };
	list.common.msgType = CB_FORMAT_LIST;
	list.numFormats = text ? 1 : 0;
	list.formats = text ? &format : NULL;
	if (text)
		MRDP_DBG("clipboard: announcing text");
	else
		MRDP_DBG("clipboard: announcing no text (pasteboard holds: %s)",
		         types.length ? types.UTF8String : "nothing");
	return _cliprdr->ServerFormatList(_cliprdr, &list);
}

static UINT on_client_capabilities(CliprdrServerContext* context,
                                   const CLIPRDR_CAPABILITIES* capabilities)
{
	(void)context;
	(void)capabilities;
	return CHANNEL_RC_OK;
}

static UINT on_client_format_list(CliprdrServerContext* context, const CLIPRDR_FORMAT_LIST* list)
{
	MRDPClipboard* self = clipboard_of(context);

	CLIPRDR_FORMAT_LIST_RESPONSE response = { 0 };
	response.common.msgType = CB_FORMAT_LIST_RESPONSE;
	response.common.msgFlags = CB_RESPONSE_OK;
	UINT rc = context->ServerFormatListResponse(context, &response);
	if (rc != CHANNEL_RC_OK)
		return rc;

	BOOL hasText = NO;
	for (UINT32 i = 0; i < list->numFormats; i++)
		hasText = hasText || list->formats[i].formatId == CF_UNICODETEXT;

	const BOOL first = !self->_clientListSeen;
	self->_clientListSeen = YES;

	if (!self->_permission.controls)
		return CHANNEL_RC_OK;

	if (hasText)
	{
		const unsigned long generation = atomic_fetch_add(&self->_generation, 1) + 1;
		MRDP_DBG("clipboard: the client has text to paste; offering it to Mac apps");
		dispatch_async(dispatch_get_main_queue(), ^{
			[self promiseClientText:generation];
		});
		return CHANNEL_RC_OK;
	}

	// When the client starts with nothing to paste, offer what the Mac has.
	if (first)
		return [self announceLocal];
	return CHANNEL_RC_OK;
}

static UINT on_client_format_list_response(CliprdrServerContext* context,
                                           const CLIPRDR_FORMAT_LIST_RESPONSE* response)
{
	(void)context;
	if (response->common.msgFlags & CB_RESPONSE_FAIL)
		MRDP_DBG("clipboard: the client refused our format list");
	return CHANNEL_RC_OK;
}

static UINT on_client_format_data_request(CliprdrServerContext* context,
                                          const CLIPRDR_FORMAT_DATA_REQUEST* request)
{
	CLIPRDR_FORMAT_DATA_RESPONSE response = { 0 };
	response.common.msgType = CB_FORMAT_DATA_RESPONSE;

	NSMutableData* data = nil;
	if (request->requestedFormatId == CF_UNICODETEXT && clipboard_of(context)->_permission.controls)
	{
		NSString* text = [clipboard_of(context) localText];
		if (text)
		{
			// Windows expects CRLF line ends and a terminating NUL.
			text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
			text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
			data = [[text dataUsingEncoding:NSUTF16LittleEndianStringEncoding] mutableCopy];
			const uint16_t nul = 0;
			[data appendBytes:&nul length:sizeof(nul)];
		}
	}

	if (data && data.length <= UINT32_MAX)
	{
		response.common.msgFlags = CB_RESPONSE_OK;
		response.common.dataLen = (UINT32)data.length;
		response.requestedFormatData = data.bytes;
	}
	else
		response.common.msgFlags = CB_RESPONSE_FAIL;
	return context->ServerFormatDataResponse(context, &response);
}

static NSString* text_of_response(const CLIPRDR_FORMAT_DATA_RESPONSE* response);

static UINT on_client_format_data_response(CliprdrServerContext* context,
                                           const CLIPRDR_FORMAT_DATA_RESPONSE* response)
{
	MRDPClipboard* self = clipboard_of(context);
	if (!self->_requestPending)
		return CHANNEL_RC_OK;
	self->_requestPending = NO;
	NSString* text = text_of_response(response);
	if (text)
		MRDP_DBG("clipboard: took %lu characters from the client", (unsigned long)text.length);
	else
		MRDP_DBG("clipboard: the client sent no text");
	[self->_lock lock];
	self->_clientText = text;
	self->_textGeneration = self->_fetchGeneration;
	[self->_lock unlock];
	dispatch_semaphore_signal(self->_fetched);
	return CHANNEL_RC_OK;
}

static NSString* text_of_response(const CLIPRDR_FORMAT_DATA_RESPONSE* response)
{
	if ((response->common.msgFlags & CB_RESPONSE_FAIL) || !response->requestedFormatData ||
	    response->common.dataLen > MRDP_CLIPBOARD_MAX)
		return nil;

	// UTF-16LE, up to the first NUL.
	const uint8_t* bytes = response->requestedFormatData;
	size_t units = response->common.dataLen / 2;
	for (size_t i = 0; i < units; i++)
	{
		if (bytes[2 * i] == 0 && bytes[2 * i + 1] == 0)
		{
			units = i;
			break;
		}
	}
	NSString* text = [[NSString alloc] initWithBytes:bytes
	                                          length:units * 2
	                                        encoding:NSUTF16LittleEndianStringEncoding];
	return [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
}

- (BOOL)open
{
	if (_open)
		return YES;
	_cliprdr = cliprdr_server_context_new(_vcm);
	if (!_cliprdr)
		return NO;
	_cliprdr->custom = (__bridge void*)self;
	_cliprdr->rdpcontext = _context;
	_cliprdr->autoInitializationSequence = FALSE;
	_cliprdr->useLongFormatNames = TRUE;
	_cliprdr->ClientCapabilities = on_client_capabilities;
	_cliprdr->ClientFormatList = on_client_format_list;
	_cliprdr->ClientFormatListResponse = on_client_format_list_response;
	_cliprdr->ClientFormatDataRequest = on_client_format_data_request;
	_cliprdr->ClientFormatDataResponse = on_client_format_data_response;

	if (_cliprdr->Open(_cliprdr) != CHANNEL_RC_OK)
	{
		MRDP_ERR("could not open the clipboard channel");
		cliprdr_server_context_free(_cliprdr);
		_cliprdr = NULL;
		return NO;
	}

	// The general capability set, then Monitor Ready: the client answers
	// with its capabilities and its format list.
	CLIPRDR_GENERAL_CAPABILITY_SET general = { 0 };
	general.capabilitySetType = CB_CAPSTYPE_GENERAL;
	general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
	general.version = CB_CAPS_VERSION_2;
	general.generalFlags = CB_USE_LONG_FORMAT_NAMES;
	CLIPRDR_CAPABILITIES caps = { 0 };
	caps.common.msgType = CB_CLIP_CAPS;
	caps.common.dataLen = 4 + CB_CAPSTYPE_GENERAL_LEN;
	caps.cCapabilitiesSets = 1;
	caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&general;
	CLIPRDR_MONITOR_READY ready = { 0 };
	ready.common.msgType = CB_MONITOR_READY;
	if (_cliprdr->ServerCapabilities(_cliprdr, &caps) != CHANNEL_RC_OK ||
	    _cliprdr->MonitorReady(_cliprdr, &ready) != CHANNEL_RC_OK)
	{
		MRDP_ERR("could not start the clipboard channel");
		(void)_cliprdr->Close(_cliprdr);
		cliprdr_server_context_free(_cliprdr);
		_cliprdr = NULL;
		return NO;
	}

	_open = YES;
	[self startWatching];
	MRDP_INFO("clipboard shared");
	return YES;
}

- (BOOL)check
{
	if (!_open)
		return YES;
	HANDLE event = _cliprdr->GetEventHandle(_cliprdr);
	if (event && WaitForSingleObject(event, 0) == WAIT_OBJECT_0)
	{
		const UINT rc = _cliprdr->CheckEventHandle(_cliprdr);
		if (rc != CHANNEL_RC_OK)
		{
			MRDP_ERR("clipboard channel error %u", rc);
			return NO;
		}
	}
	// A Mac app is pasting the client's text: ask the client for it.
	const unsigned long want = atomic_load(&_wantGeneration);
	if (want && want != _fetchGeneration && !_requestPending)
	{
		BOOL have = NO;
		[_lock lock];
		have = _textGeneration == want;
		[_lock unlock];
		if (!have)
		{
			CLIPRDR_FORMAT_DATA_REQUEST request = { 0 };
			request.common.msgType = CB_FORMAT_DATA_REQUEST;
			request.requestedFormatId = CF_UNICODETEXT;
			_fetchGeneration = want;
			_requestPending = YES;
			_requests++;
			if (_cliprdr->ServerFormatDataRequest(_cliprdr, &request) != CHANNEL_RC_OK)
			{
				dispatch_semaphore_signal(_fetched);
				return NO;
			}
		}
	}
	// Announce Mac changes only once the client has said what it has, so
	// the first exchange happens in the order clients expect.
	if (_clientListSeen && _permission.controls && atomic_exchange(&_localChanged, false))
	{
		if ([self announceLocal] != CHANNEL_RC_OK)
			return NO;
	}
	return YES;
}

- (void)close
{
	// Frees a Mac app waiting for the client's text.
	atomic_store(&_closing, true);
	dispatch_semaphore_signal(_fetched);
	if (_open)
		MRDP_INFO("clipboard: fetched the client's text %lu times", _requests);
	if (_timer)
	{
		// Cancelled sources run no more handlers; the empty block waits for
		// one that is running, so the wake event is not set after this.
		dispatch_source_t timer = _timer;
		_timer = nil;
		dispatch_source_cancel(timer);
		on_main_sync(^{
		});
	}
	if (_cliprdr)
	{
		if (_open)
			(void)_cliprdr->Close(_cliprdr);
		cliprdr_server_context_free(_cliprdr);
		_cliprdr = NULL;
	}
	_open = NO;
}

@end
