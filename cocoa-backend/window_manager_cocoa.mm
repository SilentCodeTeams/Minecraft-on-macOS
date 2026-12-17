#include "window_manager_cocoa.h"
#include "window_cocoa.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <dlfcn.h>
#include <cstring>
#include <cstdio>

// macOS: 直接从 ANGLE 的 libEGL/libGLESv2 取函数指针
// eglGetProcAddress 在未初始化 display 时可能返回 null，因此加 dlsym 兜底
typedef void* (*PFN_EGLGETPROCADDRESS)(const char*);


// 兼容性 shim：Metal 后端会广告 GL_ANGLE_polygon_mode，游戏的工作线程可能在没有
// 当前上下文的情况下调用它，导致落到 Apple libGL 的 glPolygonMode 并崩溃。
// 这里做“有上下文才转发，无上下文则跳过”的安全处理。
static void (*g_anglePolygonMode)(unsigned int, unsigned int) = nullptr;

static void cocoa_polygon_mode_shim(unsigned int face, unsigned int mode) {
    if (eglGetCurrentContext() == EGL_NO_CONTEXT) return;   // 该线程无上下文，安全跳过
    if (g_anglePolygonMode) g_anglePolygonMode(face, mode);
}

static void* cocoa_proc_addr(const char* name) {
    bool qcdbg = strstr(name, "QueryCounter") != nullptr;
    if (qcdbg) fprintf(stderr, "QC_PROC name=%s\n", name);
    // 特例：多边形模式（见上方注释）
    if (strcmp(name, "glPolygonMode") == 0) {
        if (!g_anglePolygonMode) {
            g_anglePolygonMode = (void (*)(unsigned int, unsigned int))eglGetProcAddress("glPolygonModeANGLE");
            if (!g_anglePolygonMode) g_anglePolygonMode = (void (*)(unsigned int, unsigned int))eglGetProcAddress("glPolygonMode");
        }
        return (void*)cocoa_polygon_mode_shim;
    }

    // 1) ANGLE 自己的 eglGetProcAddress（最权威）
    void* p = (void*)eglGetProcAddress(name);
    if (qcdbg) fprintf(stderr, "QC eglGetProcAddress -> %p\n", p);
    if (p) return p;

    // 1b) EXT 别名兜底（必须在 dlsym(handle) 之前！macOS 的 dlsym(handle) 找不到符号时
    //     会回退全局 flat lookup → 命中 Apple libGL 的同名符号 → 没有 CGL 上下文 → 崩）
    if (!strstr(name, "EXT") && !strstr(name, "ANGLE")) {
        std::string extn = std::string(name) + "EXT";
        void* pe = (void*)eglGetProcAddress(extn.c_str());
        if (qcdbg) fprintf(stderr, "QC eglGetProcAddress(EXT) -> %p\n", pe);
        if (pe) return pe;
    }

    // 2) 直接从 ANGLE 的 libGLESv2 取符号
    //    注意：必须在 RTLD_DEFAULT 之前！否则像 glPolygonMode 这类同名符号
    //    会命中 Apple 的 libGL，在没有 CGL 上下文的渲染线程上直接崩溃。
    static void* gles_handle = nullptr;
    static bool tried = false;
    if (!tried) {
        tried = true;
        gles_handle = dlopen("libGLESv2.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (!gles_handle) gles_handle = dlopen("@loader_path/../../Frameworks/libGLESv2.dylib", RTLD_LAZY | RTLD_LOCAL);
    }
    if (gles_handle) {
        p = dlsym(gles_handle, name);
        if (qcdbg) { fprintf(stderr, "QC gles dlsym -> %p\n", p); if (p) { Dl_info di; if (dladdr(p, &di)) fprintf(stderr, "QC dlsym src %s\n", di.dli_fname); } }
        if (p) {
            Dl_info di;
            bool ok = dladdr(p, &di) && di.dli_fname && (strstr(di.dli_fname, "libGLESv2") || strstr(di.dli_fname, "libEGL"));
            if (ok) return p;
            p = nullptr;   // 全局 flat lookup 摸到 Apple libGL → 不接受
        }
    }

    // 3) 最后才查全局符号表（可能命中系统库）
    void* qcdef = dlsym(RTLD_DEFAULT, name);
    if (qcdbg) fprintf(stderr, "QC RTLD_DEFAULT -> %p\n", qcdef);
    return qcdef;
}

CocoaWindowManager::CocoaWindowManager() {
    fprintf(stderr, "CocoaWindowManager: ready (native Metal layer backend)\n");
}

std::shared_ptr<GameWindow>
CocoaWindowManager::createWindow(const std::string& title, int width, int height, GraphicsApi api) {
    return std::shared_ptr<GameWindow>(new CocoaGameWindow(title, width, height, api));
}

GameWindowManager::ProcAddrFunc CocoaWindowManager::getProcAddrFunc() {
    return (GameWindowManager::ProcAddrFunc)cocoa_proc_addr;
}

void CocoaWindowManager::addGamepadMappingFile(const std::string& path) {
    (void)path;  // macOS 手柄走 GameController framework（下一步接入）
}

void CocoaWindowManager::addGamePadMapping(const std::string& content) {
    (void)content;
}

// instance / getManager() 由 game_window_manager.cpp 提供，这里只提供 createManager
std::shared_ptr<GameWindowManager> GameWindowManager::createManager() {
    return std::shared_ptr<GameWindowManager>(new CocoaWindowManager());
}
