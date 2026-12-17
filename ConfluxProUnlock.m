#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <CoreFoundation/CoreFoundation.h>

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
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumTypeKey]) {
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            NSLog(@"[ConfluxProUnlock] premiumType read intercepted -> ultra");
        });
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
        NSLog(@"[ConfluxProUnlock] Core Data sideload hooks installed (CloudKit entitled=%s)",
              hasCloudKitEntitlement() ? "yes" : "no");
    } else {
        NSLog(@"[ConfluxProUnlock] Core Data classes not available");
    }
}

static void installMMKVHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = NSClassFromString(@"MMKV");
    if (!cls) {
        NSLog(@"[ConfluxProUnlock] MMKV class not found yet");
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
    NSLog(@"[ConfluxProUnlock] MMKV hooks installed");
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
        installMMKVHooks();
        installCoreDataHooks();
        dispatch_async(dispatch_get_main_queue(), ^{
            // Retry in case the host loads MMKV lazily after our constructor.
            installMMKVHooks();
            installCoreDataHooks();
            forcePremiumState();
        });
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
