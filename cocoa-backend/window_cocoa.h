#pragma once

#include <game_window.h>
#include <string>
#include <cstdio>
#include <mutex>
#include <unordered_map>
#include <vector>

// macOS 原生窗口后端：NSWindow + NSView + CAMetalLayer
// ANGLE 在 macOS 上要求 EGLNativeWindowType 是 CAMetalLayer*，X11 窗口会导致崩溃
class CocoaGameWindow : public GameWindow {
public:
    CocoaGameWindow(std::string const& title, int width, int height, GraphicsApi api);
    ~CocoaGameWindow() override;

    void makeCurrent(bool c) override;
    void setIcon(std::string const& iconPath) override;
    void show() override;
    void close() override;
    void pollEvents() override;
    void setCursorDisabled(bool disabled) override;
    bool getCursorDisabled() override;
    bool getFullscreen() override;
    void setFullscreen(bool fullscreen) override;
    void getWindowSize(int& width, int& height) const override;
    void setClipboardText(std::string const& text) override;
    void swapBuffers() override;
    void setSwapInterval(int interval) override;

    void startTextInput() override;
    void stopTextInput() override;
    void setFullscreenMode(const FullscreenMode& mode) override;
    FullscreenMode getFullscreenMode() override;
    std::vector<FullscreenMode> getFullscreenModes() override;

    // --- 供 ContentView 回调（ObjC++ 侧调用）---
    void handleClose();
    void handleResize(int w, int h);
    void handleDrawableSizeChanged();
    void handleKeyboard(int keyCode, bool isDown, bool isRepeat, bool capsLock);
    void handleFlagsChanged(int keyCode, bool capsLock);
    void handleText(std::string const& text);
    void handleMouseButton(double x, double y, int button, bool pressed);
    void handleMouseMove(double x, double y, bool relative);
    void handleMouseScroll(double x, double y, double dx, double dy);
    void handleDrop(std::string const& path);
    void handlePaste(std::string const& text);

    bool isTextInputActive() const { return textInputActive; }
    GraphicsApi getGraphicsApi() const { return graphicsApi; }
    int getContentWidth() const { return width; }
    int getContentHeight() const { return height; }

private:
    void initEgl();
    void destroyEgl();

    std::string title;
    int width, height;
    GraphicsApi graphicsApi;
    std::recursive_mutex eglMutex;
    std::unordered_map<unsigned long long, void*> threadContexts;  // 线程 → 共享上下文
    unsigned long long mainThreadId = 0;   // 同一 EGL 上下文被多线程并发的串行化保护

    void* nsWindow = nullptr;     // NSWindow*
    void* nsView = nullptr;       // ContentView*
    void* metalLayer = nullptr;   // CAMetalLayer*

    void* eglDisplay = nullptr;   // EGLDisplay
    void* eglSurface = nullptr;   // EGLSurface
    void* eglContext = nullptr;   // EGLContext
    void* eglConfig  = nullptr;   // EGLConfig

    bool cursorDisabled = false;
    bool fullscreen = false;
    bool textInputActive = false;
    bool shown = false;
    int swapInterval = 1;
    bool closed = false;
    std::string usedBackend;   // "metal" | "egl"，用于持久化

    // 帧回读呈现（OpenGL 后端不直接进 CAMetalLayer，需要我们自己搬）
    bool readbackMode = false;
    bool iosurfaceMode = false;
    void* iosurface = nullptr;   // IOSurfaceRef
    void* presentLayer = nullptr;      // CALayer*
    void* readbackBuf = nullptr;       // 像素缓冲
    void* flipBuf = nullptr;           // 翻转缓冲
    int readbackW = 0, readbackH = 0;
    bool presentFlip = false;
};
