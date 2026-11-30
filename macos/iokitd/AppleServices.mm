// Built into Darling's iokitd by macos/install.sh (under iokitd's own licence, the GPL version 3 or later).
//
// The services of a Mac's IOKit that Apple's own programs look for at start and that iokitd, made for programs
// running on Darling's libraries, does not have. Each is here as far as its first client needs it: WindowServer
// stops at once without IOHIDSystem.

#include "IOService.h"
#include "ServiceRegistry.h"
#include <IOKit/IOKitKeys.h>
#include <cstdio>
#include <cstdlib>
#include <string>
#import <Foundation/Foundation.h>

class AppleService : public IOService
{
public:
	AppleService(const char* name, NSDictionary* properties) : m_name(name), m_properties([properties retain]) {}

	const char* className() const override { return m_name.c_str(); }

	NSDictionary* matchingDictionary() override
	{
		NSString* name = [NSString stringWithUTF8String: m_name.c_str()];
		return @{ @"IOProviderClass": name, @"IOClass": name };
	}

	NSDictionary* getProperties() override { return m_properties; }

private:
	std::string m_name;
	NSDictionary* m_properties;
};

void registerAppleServices(ServiceRegistry* registry)
{
	static AppleService* hidSystem = new AppleService("IOHIDSystem", @{
		@"HIDParameters": @{},
		@"IOClass": @"IOHIDSystem",
	});
	registry->registerService(hidSystem);
	hidSystem->registerInPlane(kIOServicePlane, "IOHIDSystem", IORegistryEntry::root());
}
