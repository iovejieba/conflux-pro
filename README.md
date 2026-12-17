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
