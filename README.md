# Conflux Pro/Ultra Unlock (3.0.0)

基于运行时 Hook 的 Conflux 解锁 dylib，面向 TrollStore / 自签 IPA。

## 结论

- **不直接 patch 主程序**。3.0.0 的 Swift 逻辑地址会随版本变化，直接改二进制偏移维护成本高。
- **SenPlayer POC 只作为注入框架参考**，不能直接套用它的业务 Hook：
  - SenPlayer 使用 `UserDefaults` + `hasPro / ProId / formalProDate`；
  - Conflux 使用 **MMKV**，实例 ID 为 `giwppioca`（cryptKey 也是同一字符串的 UTF-8 数据），状态 key 为：
    - `c`：`Int32`，`0 = none`，`1 = pro`，`2 = ultra`
    - `exp`：`Double`，到期时间（Unix 秒）
    - `lt`：`Bool`，是否终身
- 2.2.3 与 3.0.0 都沿用这套存储契约；3.0.0 新增了 `ultra`，但只是 `c` 的值从 1 扩展到 2。因此 **Hook `MMKV` 的 ObjC 存取方法即可跨版本工作**，不需要硬编码 Swift 偏移。

## 实现

`ConfluxProUnlock.m` 在 `MMKV` 类上 swizzle：

- `getInt32ForKey:` / `getDoubleForKey:` / `getBoolForKey:`
- `setInt32:forKey:` / `setDouble:forKey:` / `setBool:forKey:`
- `removeValueForKey:` / `removeValuesForKeys:` / `clearAll`

只对 `mmapID == giwppioca` 的实例生效，读取时返回：

```
c   = 2                    // ultra
exp = now + 100 年
lt  = YES
```

同时周期性地把状态写回 MMKV，防止 StoreKit 回调或设置清理把值覆盖掉。

## 云编译

GitHub Actions 使用 **ubuntu-latest**，不占用 macOS 免费额度：

1. 克隆 Theos；
2. 下载 `L1ghtmann/llvm-project` 的 Linux iOS 交叉工具链；
3. 下载 `theos/sdks`；
4. `make FINALPACKAGE=1 DEBUG=0` 产出 `ConfluxProUnlock.dylib`。

产物在 Actions 的 `ConfluxProUnlock-dylib` artifact 中。

## 注入 IPA

```bash
python3 inject.py \
  --ipa Conflux_3.0.0.ipa \
  --dylib ConfluxProUnlock.dylib \
  --out Conflux_3.0.0_Ultra.ipa
```

`inject.py` 只做两件事：

1. 把 dylib 复制到 `.app/Frameworks/`；
2. 在主程序 load commands 末尾追加 `LC_LOAD_DYLIB`。

不改代码段、不抹掉原签名/entitlements，交给 TrollStore 安装时重签。

## iOS 3.x（iOS 17+）

iOS 3.0.0 不再做 iOS 16 回退；它面向 iOS 17.0+，可直接用同一套 dylib 注入：

```bash
python3 inject.py \
  --ipa "app.svn.Conflux-3.0.0.ipa" \
  --dylib ConfluxProUnlock.dylib \
  --force-ios3-ultra --out Conflux_3.0.0_Ultra_iOS.ipa
```

`--force-ios3-ultra` 对 3.0.0 二进制做两处补丁：

- 本地 `PremiumType` 读取函数（`0x107d94`）改为直接返回 `2`；
- `ResolvedPremium` 汇总写入处强制写 `type=Ultra`、`isLifetime=true`，压过服务端 IAP entitlement 快照返回的 `none`。

新版 dylib 会在构造时扫描主程序 `__TEXT` 中的唯一签名，**在内存中**自行应用同样的两处补丁（tvOS 2.2.0 的 getter 同样处理），因此单独把 `ConfluxProUnlock.dylib` 注入未改代码的商店版 IPA 也能生效，不需要预先做二进制 patch。`--force-ios3-ultra` / `--force-tvos-ultra` 仅作为双保险的静态补丁选项保留。

## tvOS 2.2.0 与侧载闪退

tvOS 版 Conflux 2.2.0 的会员存储也是 MMKV 实例 `giwppioca`，键 `c/exp/lt` 与 iOS 相同，dylib 可直接复用。

侧载崩溃日志 `Conflux-2026-12-17-203714.ips` 显示：

- 崩溃发生在 `-[NSManagedObjectContext save:]` → `NSPersistentStoreCoordinator _introspectLastErrorAndThrow`，抛出未捕获的 `NSException` 后 `SIGABRT`；
- 已加载的注入库只有 `tvSideLoadFix.dylib`，没有 `ConfluxProUnlock.dylib`；
- 原包 entitlements 带 `CloudKit` / `iCloud.app.svn.Conflux` / `group.app.svn.Conflux`，侧载签名后这些权限失效或变成陈旧值，`NSPersistentCloudKitContainer` 无法加载本地 store，后台保存时就抛异常。

当前 dylib 增加了两层处理：

1. 在 `NSPersistentContainer` 加载 store 前清掉 `cloudKitContainerOptions`，强制走本地 SQLite store（不依赖侧载的 iCloud 权限）；
2. 包裹 `-[NSManagedObjectContext save:]`，捕获残余 Core Data `NSException`，转成 `NSError` 返回 `NO`，避免 `SIGABRT`。

生成 tvOS 包：

```bash
python3 patch_platform.py --input dist-ConfluxProUnlock.dylib \
  --output dist-ConfluxProUnlock-tvOS.dylib --platform tvos --minos 16.0
python3 inject.py \
  --ipa "Conflux (tvOS)_2.2.0.ipa" \
  --dylib dist-ConfluxProUnlock-tvOS.dylib \
  --extra-dylib tvSideLoadFix.dylib \
  --tvos --force-tvos-ultra --out Conflux_2.2.0_tvOS_Ultra.ipa
```

`--extra-dylib` 可重复，用来保留现有的防闪退库。注入后主程序应同时包含两条 `LC_LOAD_DYLIB`，`ConfluxProUnlock-tvOS.dylib` 的 `LC_BUILD_VERSION` 平台应为 3（tvOS），并由侧载工具重新签名整个 IPA；tvOS dylib 已用 `ldid` 做 ad-hoc 签名。

`--force-tvos-ultra` 会额外把 tvOS 2.2.0 的 `PremiumType` getter（文件偏移 `0xafa50`）改成 `mov w0,#2; ret`。该 getter 原本从 `giwppioca` MMKV 的 `c` 键读取并映射 `1=Pro / 2=Ultra`；直接改入口可以避免 PremiumType 在启动时被缓存成 `none`，确保 UI 和功能检查都拿到 Ultra。

## 验证

安装后查看日志：

```bash
log stream --predicate 'eventMessage CONTAINS "ConfluxProUnlock"'
```

应出现：

```
[ConfluxProUnlock] MMKV hooks installed
[ConfluxProUnlock] premium state written: c=2 ...
```

然后打开 App，Pro/Ultra 功能应处于解锁状态。首次安装若签名不被接受，用 TrollStore 或自签工具重签即可。
