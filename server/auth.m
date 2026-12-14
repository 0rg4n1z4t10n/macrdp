// macrdp: client authentication.

#import <Foundation/Foundation.h>
#import <OpenDirectory/OpenDirectory.h>

#include <string.h>

#include "auth.h"
#include "log.h"

static bool consttime_equal(const char* a, const char* b)
{
	const size_t la = strlen(a);
	const size_t lb = strlen(b);
	unsigned char diff = (unsigned char)(la != lb);
	for (size_t i = 0; i < la; i++)
		diff |= (unsigned char)(a[i] ^ b[i % (lb ? lb : 1)]);
	return diff == 0;
}

static bool verify_system(const char* user, const char* password)
{
	@autoreleasepool
	{
		// Only the account that owns this session may connect: it is the one
		// whose screen and input are shared.
		NSString* owner = NSUserName();
		NSString* name = @(user);
		NSRange slash = [name rangeOfString:@"\\"];
		if (slash.location != NSNotFound)
			name = [name substringFromIndex:slash.location + 1];
		if (![name isEqualToString:owner] && ![name isEqualToString:NSFullUserName()])
		{
			MRDP_INFO("login as '%s' refused: only '%s' can connect", user, owner.UTF8String);
			return false;
		}

		NSError* err = nil;
		ODNode* node = [ODNode nodeWithSession:[ODSession defaultSession]
		                                  type:kODNodeTypeAuthentication
		                                 error:&err];
		ODRecord* rec = [node recordWithRecordType:kODRecordTypeUsers
		                                      name:owner
		                                attributes:nil
		                                     error:&err];
		if (!rec)
		{
			MRDP_ERR("cannot look up user '%s': %s", owner.UTF8String,
			         err.localizedDescription.UTF8String);
			return false;
		}
		return [rec verifyPassword:@(password) error:&err];
	}
}

bool mrdp_authenticate(mrdp_auth_mode mode, const char* user, const char* domain,
                       const char* password)
{
	(void)domain;
	switch (mode)
	{
		case MRDP_AUTH_NONE:
			return true;
		case MRDP_AUTH_PASSWORD:
		{
			const char* expected = getenv("MACRDP_PASSWORD");
			if (!expected || !*expected || !password)
				return false;
			return consttime_equal(password, expected);
		}
		case MRDP_AUTH_SYSTEM:
		default:
			if (!user || !*user || !password)
				return false;
			return verify_system(user, password);
	}
}
