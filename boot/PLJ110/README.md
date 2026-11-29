# boot/PLJ110

把 **你这台手机当前系统版本** 的原厂 `boot.img` 放在这里，文件名必须是 `boot.img`。

```text
boot/PLJ110/boot.img
```

要求：

- 必须与设备当前 ColorOS 版本（PLJ110 16.0.9.401 CN01）对应
- 必须是 Android 16 的 GKI 布局（`boot.img` 只含 kernel，ramdisk 在 `init_boot.img`）
- 从官方固件包提取：`.ozip → payload.bin → payload_dumper`，取 `boot.img`

不放进仓库也可以：触发 workflow 时把直链填进 `boot_img_url` 参数。

> 这个文件只用来当**打包模板**（保留 header 参数、压缩格式、dtb）。
> 替换过程只改 kernel 段，不会把原厂内核带进产物。