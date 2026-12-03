#pragma once
#ifdef _WIN32
#include <windows.h>

#include <functional>
#include <string>
#include <vector>

#include "CandidateLayout.h"

struct CandidateWindowItem {
    std::wstring text;
    std::wstring comment;
};

enum class CandidateWindowTheme {
    Dark,
    Light,
};

class CandidateWindow final {
public:
    CandidateWindow() = default;
    CandidateWindow(const CandidateWindow &) = delete;
    CandidateWindow &operator=(const CandidateWindow &) = delete;
    ~CandidateWindow();

    bool Create(HINSTANCE, HWND owner = nullptr);
    void SetTheme(CandidateWindowTheme);
    void SetAppearance(const fengyu::CandidateAppearance &appearance);
    const fengyu::CandidateAppearance &appearance() const { return appearance_; }

    void SetActionCallbacks(std::function<void(size_t)> on_select,
                            std::function<void(int)> on_page);

    void ShowAt(POINT, UINT dpi, const std::vector<CandidateWindowItem> &,
                size_t highlighted, size_t page, size_t page_count);
    void Hide();

    fengyu::CandidateHitResult HitTest(int client_x, int client_y) const;
    DWORD last_error() const { return last_error_; }

private:
    friend struct CandidateWindowTestAccess;

    template <typename Handle>
    class ScopedGdiHandle final {
    public:
        ScopedGdiHandle() = default;
        explicit ScopedGdiHandle(Handle handle) : handle_(handle) {}
        ~ScopedGdiHandle() { Reset(); }
        ScopedGdiHandle(const ScopedGdiHandle &) = delete;
        ScopedGdiHandle &operator=(const ScopedGdiHandle &) = delete;
        ScopedGdiHandle(ScopedGdiHandle &&other) noexcept
            : handle_(other.handle_) {
            other.handle_ = nullptr;
        }
        ScopedGdiHandle &operator=(ScopedGdiHandle &&other) noexcept {
            if (this != &other) {
                Reset();
                handle_ = other.handle_;
                other.handle_ = nullptr;
            }
            return *this;
        }
        void Reset(Handle replacement = nullptr) {
            if (handle_) DeleteObject(handle_);
            handle_ = replacement;
        }
        Handle get() const { return handle_; }
        explicit operator bool() const { return handle_ != nullptr; }

    private:
        Handle handle_ = nullptr;
    };

    struct FontSet {
        UINT dpi = 0;
        std::wstring chinese_face;
        std::wstring english_face;
        fengyu::CandidateDensity density = fengyu::CandidateDensity::Standard;
        ScopedGdiHandle<HFONT> chinese_primary;
        ScopedGdiHandle<HFONT> english_primary;
        ScopedGdiHandle<HFONT> chinese_secondary;
        ScopedGdiHandle<HFONT> english_secondary;
        ScopedGdiHandle<HFONT> chinese_index_bold;
        ScopedGdiHandle<HFONT> english_index_bold;
        ScopedGdiHandle<HFONT> arrows;
    };

    static LRESULT CALLBACK WndProc(HWND, UINT, WPARAM, LPARAM);
    void EnsureFonts() const;
    void Paint(HDC);
    void ApplyFrameStyle(int width, int height);
    std::vector<fengyu::CandidateItemMeasure> MeasureItems(HDC) const;

    HWND hwnd_{};
    DWORD last_error_ = ERROR_SUCCESS;
    UINT dpi_ = 96;
    size_t highlighted_ = 0;
    size_t page_ = 0;
    size_t page_count_ = 0;
    // True when DWM draws rounded corners and the border (Windows 11).
    bool dwm_frame_ = false;
    bool custom_rgn_applied_ = false;
    int last_rgn_width_ = 0;
    int last_rgn_height_ = 0;
    int last_rgn_radius_ = -1;
    CandidateWindowTheme theme_ = CandidateWindowTheme::Dark;
    fengyu::CandidateAppearance appearance_;
    std::vector<CandidateWindowItem> items_;
    fengyu::CandidateLayoutResult layout_;
    mutable FontSet fonts_;
    std::function<void(size_t)> on_select_;
    std::function<void(int)> on_page_;
};
#endif
