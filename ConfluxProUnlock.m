#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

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
    if (isTargetMMKV(self) && [key isEqualToString:kPremiumTypeKey]) return kUltraType;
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

static void installMMKVHooks(void) {
    Class cls = NSClassFromString(@"MMKV");
    if (!cls) {
        NSLog(@"[ConfluxProUnlock] MMKV class not found");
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
        dispatch_async(dispatch_get_main_queue(), ^{
            forcePremiumState();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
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
