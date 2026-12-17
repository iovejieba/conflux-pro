#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <CoreFoundation/CoreFoundation.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <sys/mman.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>
#import <stdarg.h>

static NSString *const kMMKVID = @"giwppioca";
static NSString *const kPremiumTypeKey = @"c";
static NSString *const kPremiumExpireKey = @"exp";
static NSString *const kPremiumLifetimeKey = @"lt";

static const int32_t kUltraType = 2;
static const double kSecondsPerDay = 86400.0;
static const double kFarFutureDays = 365.0 * 100.0;

static int32_t (*orig_getInt32)(id, SEL, NSString *);
static double  (*orig_getDouble)(id, SEL, NSString *);
static BOOL    (*orig_getBool)(id, SEL, NSString *);
static void    (*orig_setInt32)(id, SEL, int32_t, NSString *);
static void    (*orig_setDouble)(id, SEL, double, NSString *);
static void    (*orig_setBool)(id, SEL, BOOL, NSString *);
static void    (*orig_removeValue)(id, SEL, NSString *);
static void    (*orig_removeValues)(id, SEL, NSArray *);
static void    (*orig_clearAll)(id, SEL);

static double farFutureTimestamp(void) {
    return [[NSDate date] timeIntervalSince1970] + kFarFutureDays * kSecondsPerDay;
}

// Logs to both NSLog and Documents/ConfluxProUnlock.log so sideloaded builds
// can be diagnosed through the Files app (the app enables file sharing).
static void unlockLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"%@", message);

    static dispatch_queue_t logQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("app.svn.Conflux.unlock.log", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(logQueue, ^{
        @autoreleasepool {
            NSArray<NSString *> *directories =
                NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            NSString *directory = directories.firstObject ?:
                [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
            if (!directory) return;
            NSString *path = [directory stringByAppendingPathComponent:@"ConfluxProUnlock.log"];
            NSFileManager *fileManager = [NSFileManager defaultManager];
            if (![fileManager fileExistsAtPath:path]) {
                [fileManager createFileAtPath:path contents:nil attributes:nil];
            }
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!handle) return;
            @try {
                [handle seekToEndOfFile];
                NSData *data = [[message stringByAppendingString:@"\n"]
                    dataUsingEncoding:NSUTF8StringEncoding];
                [handle writeData:data];
            } @catch (NSException *exception) {
                (void)exception;
            }
            [handle closeFile];
        }
    });
}

static BOOL isTargetMMKV(id self) {
    if (!self) return NO;
    SEL sel = sel_registerName("mmapID");
    if (![self respondsToSelector:sel]) return YES;
    NSString *mid = ((id (*)(id, SEL))objc_msgSend)(self, sel);
    return [mid isKindOfClass:[NSString class]] && [mid isEqualToString:kMMKVID];
}

static BOOL isPremiumKey(NSString *key) {
    return [key isKindOfClass:[NSString class]] &&
           ([key isEqualToString:kPremiumTypeKey] ||
            [key isEqualToString:kPremiumExpireKey] ||
            [key isEqualToString:kPremiumLifetimeKey]);
}

static int32_t my_getInt32(id self, SEL _cmd, NSString *key) {
    BOOL target = isTargetMMKV(self);
    if ([key isEqualToString:kPremiumTypeKey]) {
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            NSString *mmapID = nil;
            SEL midSel = sel_registerName("mmapID");
            if ([self respondsToSelector:midSel]) {
                mmapID = ((id (*)(id, SEL))objc_msgSend)(self, midSel);
            }
            unlockLog(@"[ConfluxProUnlock] premium key c read: mmapID=%@ target=%d orig=%d",
                      mmapID, target, orig_getInt32 != NULL);
        });
    }
    if (target && [key isEqualToString:kPremiumTypeKey]) {
        return kUltraType;
    }
    return orig_getInt32 ? orig_getInt32(self, _cmd, key) : 0;
}

static double my_getDouble(id self, SEL _cmd, NSString *key) {
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumExpireKey]) return farFutureTimestamp();
    return orig_getDouble ? orig_getDouble(self, _cmd, key) : 0.0;
}

static BOOL my_getBool(id self, SEL _cmd, NSString *key) {
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumLifetimeKey]) return YES;
    return orig_getBool ? orig_getBool(self, _cmd, key) : NO;
}

static void my_setInt32(id self, SEL _cmd, int32_t value, NSString *key) {
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumTypeKey]) value = kUltraType;
    if (orig_setInt32) orig_setInt32(self, _cmd, value, key);
}

static void my_setDouble(id self, SEL _cmd, double value, NSString *key) {
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumExpireKey]) value = farFutureTimestamp();
    if (orig_setDouble) orig_setDouble(self, _cmd, value, key);
}

static void my_setBool(id self, SEL _cmd, BOOL value, NSString *key) {
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumLifetimeKey]) value = YES;
    if (orig_setBool) orig_setBool(self, _cmd, value, key);
}

static void my_removeValue(id self, SEL _cmd, NSString *key) {
    if (isTargetMMKV(self) && isPremiumKey(key)) return;
    if (orig_removeValue) orig_removeValue(self, _cmd, key);
}

static void my_removeValues(id self, SEL _cmd, NSArray *keys) {
    if (isTargetMMKV(self)) {
        NSMutableArray *kept = [NSMutableArray array];
        for (id k in keys) {
            if (![k isKindOfClass:[NSString class]] || !isPremiumKey(k)) [kept addObject:k];
        }
        if (kept.count == 0) return;
        keys = kept;
    }
    if (orig_removeValues) orig_removeValues(self, _cmd, keys);
}

static void my_clearAll(id self, SEL _cmd) {
    if (orig_clearAll) orig_clearAll(self, _cmd);
    if (!isTargetMMKV(self)) return;
    SEL si = sel_registerName("setInt32:forKey:");
    SEL sd = sel_registerName("setDouble:forKey:");
    SEL sb = sel_registerName("setBool:forKey:");
    if (orig_setInt32) orig_setInt32(self, si, kUltraType, kPremiumTypeKey);
    if (orig_setDouble) orig_setDouble(self, sd, farFutureTimestamp(), kPremiumExpireKey);
    if (orig_setBool) orig_setBool(self, sb, YES, kPremiumLifetimeKey);
}

static void hookMethod(Class cls, SEL sel, IMP replacement, IMP *original) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (original) *original = method_getImplementation(m);
    method_setImplementation(m, replacement);
}

#pragma mark - Sideload / Core Data CloudKit fallback

static BOOL hasCloudKitEntitlement(void) {
    static dispatch_once_t onceToken;
    static BOOL entitled = NO;
    dispatch_once(&onceToken, ^{
        void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security",
                           RTLD_LAZY | RTLD_GLOBAL);
        void *handle = sec ? sec : RTLD_DEFAULT;
        typedef void *(*SecTaskCreateFromSelfFn)(CFAllocatorRef);
        typedef CFTypeRef (*SecTaskCopyValueForEntitlementFn)(void *, CFStringRef, CFErrorRef *);
        SecTaskCreateFromSelfFn createTask =
            (SecTaskCreateFromSelfFn)dlsym(handle, "SecTaskCreateFromSelf");
        SecTaskCopyValueForEntitlementFn copyValue =
            (SecTaskCopyValueForEntitlementFn)dlsym(handle, "SecTaskCopyValueForEntitlement");
        if (!createTask || !copyValue) return;

        void *task = createTask(NULL);
        if (!task) return;
        CFTypeRef services = copyValue(task, CFSTR("com.apple.developer.icloud-services"), NULL);
        if (services) {
            if (CFGetTypeID(services) == CFArrayGetTypeID()) {
                CFArrayRef array = (CFArrayRef)services;
                for (CFIndex i = 0; i < CFArrayGetCount(array); i++) {
                    CFTypeRef item = CFArrayGetValueAtIndex(array, i);
                    if (item && CFGetTypeID(item) == CFStringGetTypeID() &&
                        CFStringCompare((CFStringRef)item, CFSTR("CloudKit"), 0) == kCFCompareEqualTo) {
                        entitled = YES;
                        break;
                    }
                }
            }
            CFRelease(services);
        }
        CFRelease(task);
    });
    return entitled;
}

static void stripCloudKitIfNeeded(id container) {
    // Sideloaded signatures either drop iCloud entitlements or keep stale ones
    // whose team/container is no longer valid. NSPersistentCloudKitContainer
    // then fails to load its store and a later -save: raises instead of
    // returning NSError. The unlocked build is always sideloaded, so use the
    // local SQLite store unconditionally.
    SEL descriptionsSel = sel_registerName("persistentStoreDescriptions");
    if (![container respondsToSelector:descriptionsSel]) return;
    id descriptions = ((id (*)(id, SEL))objc_msgSend)(container, descriptionsSel);
    if (![descriptions isKindOfClass:[NSArray class]]) return;

    SEL setOptionsSel = sel_registerName("setCloudKitContainerOptions:");
    NSUInteger stripped = 0;
    for (id description in descriptions) {
        if (![description respondsToSelector:setOptionsSel]) continue;
        ((void (*)(id, SEL, id))objc_msgSend)(description, setOptionsSel, nil);
        stripped++;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSLog(@"[ConfluxProUnlock] sideload mode: stripped CloudKit options from %lu store description(s), iCloud entitlement=%s",
              (unsigned long)stripped, hasCloudKitEntitlement() ? "present (stale)" : "missing");
    });
}

static void (*orig_loadPersistentStores)(id, SEL, void (^)(id, NSError *));
static void (*orig_loadPersistentStoresCloudKit)(id, SEL, void (^)(id, NSError *));
static void (*orig_setCloudKitOptions)(id, SEL, id);

static void my_setCloudKitOptions(id self, SEL _cmd, id options) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSLog(@"[ConfluxProUnlock] sideload mode: ignoring setCloudKitContainerOptions:");
    });
    // Keep Core Data on the local SQLite store even if the app re-applies
    // CloudKit options after launch.
    if (orig_setCloudKitOptions) orig_setCloudKitOptions(self, _cmd, nil);
}

static void my_loadPersistentStores(id self, SEL _cmd, void (^completion)(id, NSError *)) {
    stripCloudKitIfNeeded(self);
    if (orig_loadPersistentStores) orig_loadPersistentStores(self, _cmd, completion);
}

static void my_loadPersistentStoresCloudKit(id self, SEL _cmd, void (^completion)(id, NSError *)) {
    stripCloudKitIfNeeded(self);
    if (orig_loadPersistentStoresCloudKit) orig_loadPersistentStoresCloudKit(self, _cmd, completion);
}

static BOOL (*orig_contextSave)(id, SEL, NSError **);

static BOOL my_contextSave(id self, SEL _cmd, NSError **error) {
    if (!orig_contextSave) return NO;
    @try {
        return orig_contextSave(self, _cmd, error);
    } @catch (NSException *exception) {
        // A sideloaded build may be missing CloudKit/App Group entitlements.
        // Core Data then raises an NSException from -save: instead of returning
        // an NSError; letting it escape aborts the process on tvOS.
        NSLog(@"[ConfluxProUnlock] caught Core Data save exception: %@: %@",
              exception.name, exception.reason);
        if (error) {
            NSString *reason = exception.reason ?: @"Core Data save raised an exception";
            *error = [NSError errorWithDomain:@"ConfluxProUnlock.CoreData"
                                         code:1
                                     userInfo:@{
                                         NSLocalizedDescriptionKey: reason,
                                         NSUnderlyingErrorKey: exception
                                     }];
        }
        return NO;
    }
}

#pragma mark - Runtime premium patches (dylib-only injection)

static uint8_t *findPattern(uint8_t *haystack, size_t haystackLength,
                            const uint8_t *needle, size_t needleLength) {
    if (!haystack || !needle || needleLength == 0 || haystackLength < needleLength) return NULL;
    size_t last = haystackLength - needleLength;
    for (size_t i = 0; i <= last; i++) {
        if (haystack[i] == needle[0] && memcmp(haystack + i, needle, needleLength) == 0) {
            return haystack + i;
        }
    }
    return NULL;
}

static uint8_t *mainTextBase(size_t *textSize) {
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; i++) {
        const struct mach_header_64 *header =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!header || header->magic != MH_MAGIC_64 || header->filetype != MH_EXECUTE) continue;
        const struct load_command *command = (const struct load_command *)(header + 1);
        for (uint32_t n = 0; n < header->ncmds; n++) {
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *segment =
                    (const struct segment_command_64 *)command;
                if (strncmp(segment->segname, "__TEXT", sizeof(segment->segname)) == 0) {
                    // Scan only __TEXT,__text so that signature byte arrays
                    // placed in __const (especially when statically linked)
                    // cannot be mistaken for the target functions.
                    const struct section_64 *section =
                        (const struct section_64 *)(segment + 1);
                    for (uint32_t s = 0; s < segment->nsects; s++) {
                        if (strncmp(section[s].sectname, "__text",
                                    sizeof(section[s].sectname)) == 0) {
                            if (textSize) *textSize = (size_t)section[s].size;
                            return (uint8_t *)header + (section[s].addr - segment->vmaddr);
                        }
                    }
                }
            }
            if (command->cmdsize == 0) break;
            command = (const struct load_command *)((const uint8_t *)command + command->cmdsize);
        }
    }
    return NULL;
}

static BOOL patchCodeBytes(void *address, const void *newBytes, size_t length) {
    extern void sys_icache_invalidate(void *start, size_t len);
    uintptr_t addr = (uintptr_t)address;
    uintptr_t pageSize = (uintptr_t)sysconf(_SC_PAGESIZE);
    if (pageSize == 0) pageSize = 0x4000;
    uintptr_t pageStart = addr & ~(pageSize - 1);
    uintptr_t pageEnd = (addr + length + pageSize - 1) & ~(pageSize - 1);
    vm_size_t regionSize = (vm_size_t)(pageEnd - pageStart);

    errno = 0;
    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)pageStart, regionSize,
                                  false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    kern_return_t vmError = kr;
    BOOL madeWritable = (kr == KERN_SUCCESS);
    if (!madeWritable) {
        errno = 0;
        if (mprotect((void *)pageStart, regionSize, PROT_READ | PROT_WRITE | PROT_EXEC) != 0) {
            int savedErrno = errno;
            unlockLog(@"[ConfluxProUnlock] code patch FAILED at %p len=%zu vm_protect=%d errno=%d",
                      address, length, vmError, savedErrno);
            return NO;
        }
    }

    memcpy(address, newBytes, length);
    sys_icache_invalidate(address, length);

    if (madeWritable) {
        kr = vm_protect(mach_task_self(), (vm_address_t)pageStart, regionSize,
                        false, VM_PROT_READ | VM_PROT_EXECUTE);
        if (kr != KERN_SUCCESS) {
            mprotect((void *)pageStart, regionSize, PROT_READ | PROT_EXEC);
        }
    } else {
        mprotect((void *)pageStart, regionSize, PROT_READ | PROT_EXEC);
    }
    BOOL ok = (memcmp(address, newBytes, length) == 0);
    unlockLog(@"[ConfluxProUnlock] code patch %p len=%zu vm_protect=%d mprotectFallback=%d ok=%d",
              address, length, vmError, !madeWritable, ok);
    return ok;
}

static BOOL sIOSGetterPatched = NO;
static BOOL sIOSResolvedPatched = NO;
static BOOL sIOSLifetimePatched = NO;
static BOOL sTvOSGetterPatched = NO;
static BOOL sIOSSignatureSeen = NO;
static BOOL sTvOSSignatureSeen = NO;
static BOOL sRuntimePatchDone = NO;
static int sRuntimePatchAttempts = 0;

static void applyRuntimePremiumPatches(void) {
    if (sRuntimePatchDone) return;
    sRuntimePatchAttempts++;

    size_t textSize = 0;
    uint8_t *base = mainTextBase(&textSize);
    if (!base || textSize == 0) {
        unlockLog(@"[ConfluxProUnlock] runtime scan FAILED: main __TEXT,__text not found (attempt %d)",
                  sRuntimePatchAttempts);
        return;
    }
    if (sRuntimePatchAttempts == 1) {
        unlockLog(@"[ConfluxProUnlock] runtime scan start: base=%p textSize=%zu uid=%d",
                  base, textSize, getuid());
    }

    // iOS 3.0.0 local PremiumType getter (0x107d94).
    static const uint8_t iosLocalGetterSig[] = {
        0xf4, 0x4f, 0xbe, 0xa9, 0xfd, 0x7b, 0x01, 0xa9,
        0xfd, 0x43, 0x00, 0x91, 0xe8, 0xfe, 0x01, 0xd0
    };
    // iOS 3.0.0 ResolvedPremium atom update block (0x10b61c).
    static const uint8_t iosResolvedBlockSig[] = {
        0x79, 0x03, 0x00, 0x39, 0x08, 0x1b, 0x80, 0xb9,
        0xa0, 0x83, 0x19, 0xb8, 0x1c, 0x00, 0x00, 0x12,
        0x7c, 0x6b, 0x28, 0x38
    };
    // tvOS 2.2.0 PremiumType getter (0xafa50).
    static const uint8_t tvosPremiumGetterSig[] = {
        0xf4, 0x4f, 0xbe, 0xa9, 0xfd, 0x7b, 0x01, 0xa9,
        0xfd, 0x43, 0x00, 0x91, 0xe8, 0xa3, 0x01, 0xf0
    };
    static const uint8_t returnUltra[] = {
        0x40, 0x00, 0x80, 0x52,  // mov w0, #2
        0xc0, 0x03, 0x5f, 0xd6   // ret
    };

    if (!sIOSGetterPatched) {
        uint8_t *site = findPattern(base, textSize, iosLocalGetterSig,
                                    sizeof(iosLocalGetterSig));
        if (site) {
            sIOSSignatureSeen = YES;
            sIOSGetterPatched = patchCodeBytes(site, returnUltra, sizeof(returnUltra));
            unlockLog(@"[ConfluxProUnlock] iOS getter patch at %p: %d",
                      site, sIOSGetterPatched);
        }
    }

    if (!sIOSResolvedPatched) {
        uint8_t *site = findPattern(base, textSize, iosResolvedBlockSig,
                                    sizeof(iosResolvedBlockSig));
        if (site) {
            sIOSSignatureSeen = YES;
            // mov w25,#2; strb w25,[x27]; ldrsw x8,[x24,#0x18]; mov w28,#1
            static const uint32_t resolvedWords[] = {
                0x52800059, 0x39000379, 0xb9801b08, 0x5280003c
            };
            BOOL resolvedOK = patchCodeBytes(site, resolvedWords, sizeof(resolvedWords));
            BOOL lifetimeOK = NO;
            if (resolvedOK) {
                static const uint32_t lifetimeBytesWord = 0x52800028; // mov w8,#1
                lifetimeOK = patchCodeBytes(site + 0x1DC, &lifetimeBytesWord,
                                            sizeof(lifetimeBytesWord));
            }
            sIOSResolvedPatched = resolvedOK;
            sIOSLifetimePatched = lifetimeOK;
            unlockLog(@"[ConfluxProUnlock] iOS resolved patch at %p: resolved=%d lifetime=%d",
                      site, resolvedOK, lifetimeOK);
        }
    }

    if (!sTvOSGetterPatched) {
        uint8_t *site = findPattern(base, textSize, tvosPremiumGetterSig,
                                    sizeof(tvosPremiumGetterSig));
        if (site) {
            sTvOSSignatureSeen = YES;
            sTvOSGetterPatched = patchCodeBytes(site, returnUltra, sizeof(returnUltra));
            unlockLog(@"[ConfluxProUnlock] tvOS getter patch at %p: %d",
                      site, sTvOSGetterPatched);
        }
    }

    BOOL iosDone = sIOSGetterPatched && sIOSResolvedPatched && sIOSLifetimePatched;
    BOOL tvosDone = sTvOSGetterPatched;
    if (iosDone || tvosDone) {
        sRuntimePatchDone = YES;
        unlockLog(@"[ConfluxProUnlock] runtime premium patch complete on attempt %d "
                  "(iOS=%d tvOS=%d)", sRuntimePatchAttempts, iosDone, tvosDone);
    } else {
        unlockLog(@"[ConfluxProUnlock] runtime patch incomplete on attempt %d "
                  "(seen iOS=%d tvOS=%d patched getter=%d resolved=%d lifetime=%d tv=%d)",
                  sRuntimePatchAttempts, sIOSSignatureSeen, sTvOSSignatureSeen,
                  sIOSGetterPatched, sIOSResolvedPatched, sIOSLifetimePatched,
                  sTvOSGetterPatched);
    }
}

static void installCoreDataHooks(void) {
    static BOOL installed = NO;
    if (installed) return;

    Class containerClass = NSClassFromString(@"NSPersistentContainer");
    if (!containerClass) {
        dlopen("/System/Library/Frameworks/CoreData.framework/CoreData", RTLD_LAZY | RTLD_GLOBAL);
        containerClass = NSClassFromString(@"NSPersistentContainer");
    }
    if (containerClass) {
        SEL loadSel = sel_registerName("loadPersistentStoresWithCompletionHandler:");
        Method baseMethod = class_getInstanceMethod(containerClass, loadSel);
        if (baseMethod) {
            Class cloudKitClass = NSClassFromString(@"NSPersistentCloudKitContainer");
            Method cloudKitMethod = cloudKitClass ? class_getInstanceMethod(cloudKitClass, loadSel) : NULL;
            // Hook a subclass override separately so its own implementation is chained.
            if (cloudKitMethod && cloudKitMethod != baseMethod) {
                orig_loadPersistentStoresCloudKit = (void *)method_getImplementation(cloudKitMethod);
                method_setImplementation(cloudKitMethod, (IMP)my_loadPersistentStoresCloudKit);
            }
            orig_loadPersistentStores = (void *)method_getImplementation(baseMethod);
            method_setImplementation(baseMethod, (IMP)my_loadPersistentStores);
        }

        Class descriptionClass = NSClassFromString(@"NSPersistentStoreDescription");
        Method setCloudKitMethod = descriptionClass
            ? class_getInstanceMethod(descriptionClass, sel_registerName("setCloudKitContainerOptions:"))
            : NULL;
        if (setCloudKitMethod) {
            orig_setCloudKitOptions = (void *)method_getImplementation(setCloudKitMethod);
            method_setImplementation(setCloudKitMethod, (IMP)my_setCloudKitOptions);
        }

        Class contextClass = NSClassFromString(@"NSManagedObjectContext");
        Method saveMethod = contextClass ? class_getInstanceMethod(contextClass, sel_registerName("save:")) : NULL;
        if (saveMethod) {
            orig_contextSave = (void *)method_getImplementation(saveMethod);
            method_setImplementation(saveMethod, (IMP)my_contextSave);
        }
        installed = YES;
        unlockLog(@"[ConfluxProUnlock] Core Data sideload hooks installed (CloudKit entitled=%s)",
                  hasCloudKitEntitlement() ? "yes" : "no");
    } else {
        unlockLog(@"[ConfluxProUnlock] Core Data classes not available");
    }
}

static void installMMKVHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = NSClassFromString(@"MMKV");
    if (!cls) {
        unlockLog(@"[ConfluxProUnlock] MMKV class not found yet");
        return;
    }
    hookMethod(cls, sel_registerName("getInt32ForKey:"), (IMP)my_getInt32, (IMP *)&orig_getInt32);
    hookMethod(cls, sel_registerName("getDoubleForKey:"), (IMP)my_getDouble, (IMP *)&orig_getDouble);
    hookMethod(cls, sel_registerName("getBoolForKey:"), (IMP)my_getBool, (IMP *)&orig_getBool);
    hookMethod(cls, sel_registerName("setInt32:forKey:"), (IMP)my_setInt32, (IMP *)&orig_setInt32);
    hookMethod(cls, sel_registerName("setDouble:forKey:"), (IMP)my_setDouble, (IMP *)&orig_setDouble);
    hookMethod(cls, sel_registerName("setBool:forKey:"), (IMP)my_setBool, (IMP *)&orig_setBool);
    hookMethod(cls, sel_registerName("removeValueForKey:"), (IMP)my_removeValue, (IMP *)&orig_removeValue);
    hookMethod(cls, sel_registerName("removeValuesForKeys:"), (IMP)my_removeValues, (IMP *)&orig_removeValues);
    hookMethod(cls, sel_registerName("clearAll"), (IMP)my_clearAll, (IMP *)&orig_clearAll);
    installed = YES;
    unlockLog(@"[ConfluxProUnlock] MMKV hooks installed");
}

static void forcePremiumState(void) {
    Class cls = NSClassFromString(@"MMKV");
    if (!cls) return;
    SEL factory = sel_registerName("mmkvWithID:cryptKey:");
    if (![cls respondsToSelector:factory]) return;
    NSData *cryptKey = [kMMKVID dataUsingEncoding:NSUTF8StringEncoding];
    id mmkv = ((id (*)(id, SEL, NSString *, NSData *))objc_msgSend)(
        (id)cls, factory, kMMKVID, cryptKey);
    if (!mmkv) return;

    SEL setInt = sel_registerName("setInt32:forKey:");
    SEL setDbl = sel_registerName("setDouble:forKey:");
    SEL setBool = sel_registerName("setBool:forKey:");
    if (orig_setInt32) orig_setInt32(mmkv, setInt, kUltraType, kPremiumTypeKey);
    if (orig_setDouble) orig_setDouble(mmkv, setDbl, farFutureTimestamp(), kPremiumExpireKey);
    if (orig_setBool) orig_setBool(mmkv, setBool, YES, kPremiumLifetimeKey);
    NSLog(@"[ConfluxProUnlock] premium state written: c=%d exp=%.0f lt=1", kUltraType, farFutureTimestamp());
}

__attribute__((constructor))
static void ConfluxProUnlock_init(void) {
    @autoreleasepool {
        applyRuntimePremiumPatches();
        installMMKVHooks();
        installCoreDataHooks();
        dispatch_async(dispatch_get_main_queue(), ^{
            // Retry in case the host loads MMKV lazily after our constructor.
            applyRuntimePremiumPatches();
            installMMKVHooks();
            installCoreDataHooks();
            forcePremiumState();
        });
        const int64_t retryDelaysMs[] = {200, 600, 1200, 2500};
        for (size_t i = 0; i < sizeof(retryDelaysMs) / sizeof(retryDelaysMs[0]); i++) {
            int64_t delayMs = retryDelaysMs[i];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                applyRuntimePremiumPatches();
            });
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            installMMKVHooks();
            forcePremiumState();
        });
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                         dispatch_get_main_queue());
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                                  (uint64_t)(3.0 * NSEC_PER_SEC),
                                  (uint64_t)(1.0 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            forcePremiumState();
        });
        dispatch_resume(timer);
    }
}
