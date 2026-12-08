#include "window_manager_cocoa.h"
#include "window_cocoa.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <dlfcn.h>
#include <cstdio>

// macOS: 直接从 ANGLE 的 libEGL/libGLESv2 取函数指针
// eglGetProcAddress 在未初始化 display 时可能返回 null，因此加 dlsym 兜底
typedef void* (*PFN_EGLGETPROCADDRESS)(const char*);

static void* cocoa_proc_addr(const char* name) {
    // 先走 EGL 的 proc address（同 libGLESv2 实例）
    void* p = (void*)eglGetProcAddress(name);
    if (p) return p;

    // 再查已加载镜像的全局符号表（RTLD_DEFAULT 不会重复加载）
    p = dlsym(RTLD_DEFAULT, name);
    if (p) return p;

    // 最后才按相对名 dlopen（与二进制链接名一致，避免绝对路径双份加载）
    static void* gles_handle = nullptr;
    static bool tried = false;
    if (!tried) {
        tried = true;
        gles_handle = dlopen("libGLESv2.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (!gles_handle) gles_handle = dlopen("@loader_path/../../Frameworks/libGLESv2.dylib", RTLD_LAZY | RTLD_LOCAL);
    }
    if (gles_handle) return dlsym(gles_handle, name);
    return nullptr;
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
