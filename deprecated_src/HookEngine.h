// HookEngine.h —— 不依赖 CydiaSubstrate 的自实现 hook（arm64）
//  1) 虚表槽位补丁：只改数据页，最稳，优先使用
//  2) inline hook：自实现指令重定位 + 跳板，用于必须 hook 普通函数的情况
#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------- 内存权限 ----------
// 把 [addr, addr+len) 所在页改成可写；成功返回 true，并保存旧权限到 *oldProt
bool FHMakeWritable(void *addr, size_t len, int *oldProt);
void FHRestoreProtection(void *addr, size_t len, int oldProt);

// ---------- 虚表槽位补丁 ----------
typedef struct {
    void  **slot;      // 槽位地址
    void   *original;  // 原函数
} FHVTablePatch;

// 在 vtableAddr 的第 slot 个槽位写入 replacement，原函数写到 *origOut
bool FHVTablePatchInstall(void *vtableAddr, int slot, void *replacement, void **origOut);
bool FHVTablePatchRemove(FHVTablePatch *p);

// ---------- inline hook ----------
// 目标函数入口被替换成跳转到 replacement；*origOut 得到可调用的原函数跳板
bool FHInlineHook(void *target, void *replacement, void **origOut);

// ---------- 运行时定位 ----------
// 主程序镜像基址（含 slide），失败返回 0
uintptr_t FHMainImageBase(void);
// 主程序镜像 slide
intptr_t  FHMainImageSlide(void);
// 主程序镜像是否成功定位（未找到 minecraftpe 时为 false）
bool      FHMainImageFound(void);
// 读取 C++ typeinfo 名字（typeinfo 结构：+0 vtable 指针，+8 名字字符串指针）
const char *FHTypeInfoName(void *typeinfo);

#ifdef __cplusplus
}
#endif
