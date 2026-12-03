#include "CandidateWindow.h"

#include <algorithm>
#include <cstdio>
#include <vector>

#ifdef min
#undef min
#endif
#ifdef max
#undef max
#endif

// Exercise the production sizing and painting on a hidden window. No input
// method registration or visible desktop changes are needed for this test.
struct CandidateWindowTestAccess {
    static int Prepare(CandidateWindow &window, HDC dc, UINT dpi,
                       const std::vector<CandidateWindowItem> &items,
                       size_t highlighted, size_t page_count,
                       CandidateWindowTheme theme,
                       const fengyu::CandidateAppearance &appearance) {
        window.dpi_ = dpi;
        window.items_ = items;
        window.highlighted_ = highlighted;
        window.page_ = 0;
        window.page_count_ = page_count;
        window.theme_ = theme;
        window.appearance_ = fengyu::NormalizeCandidateAppearance(appearance);
        const auto measures = window.MeasureItems(dc);
        const fengyu::LayoutRect work{0, 0, 2048, 1080};
        window.layout_ = fengyu::ComputeCandidateLayout(
            window.appearance_, static_cast<int>(dpi), measures, page_count,
            work, {0, 0});
        SetWindowPos(window.hwnd_, nullptr, 0, 0, window.layout_.width,
                     window.layout_.height, SWP_NOACTIVATE | SWP_NOZORDER);
        return window.layout_.width;
    }
    static int Height(const CandidateWindow &window) {
        return window.layout_.height;
    }
    static void Paint(CandidateWindow &window, HDC dc) { window.Paint(dc); }
};

class Bitmap {
public:
    Bitmap(int width, int height) : width(width), height(height) {
        dc = CreateCompatibleDC(nullptr);
        BITMAPINFO info{};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = width;
        info.bmiHeader.biHeight = -height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        bitmap_ = CreateDIBSection(dc, &info, DIB_RGB_COLORS,
                                   reinterpret_cast<void **>(&pixels), nullptr, 0);
        previous_ = SelectObject(dc, bitmap_);
        PatBlt(dc, 0, 0, width, height, BLACKNESS);
    }
    ~Bitmap() {
        SelectObject(dc, previous_);
        DeleteObject(bitmap_);
        DeleteDC(dc);
    }
    bool IsInk(int x, int y, bool light) const {
        if (x < 0 || x >= width || y < 0 || y >= height) return false;
        const DWORD pixel = pixels[y * width + x];
        const int red = (pixel >> 16) & 255;
        const int green = (pixel >> 8) & 255;
        const int blue = pixel & 255;
        return light ? std::max({red, green, blue}) < 130
                     : std::min({red, green, blue}) > 130;
    }
    HDC dc{};
    DWORD *pixels{};
    int width, height;

private:
    HBITMAP bitmap_{};
    HGDIOBJ previous_{};
};

int MeasureRefRun(HDC dc, HFONT font, const wchar_t *text, int len) {
    HGDIOBJ old = SelectObject(dc, font);
    RECT bounds{};
    DrawTextW(dc, text, len, &bounds,
              DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
    SelectObject(dc, old);
    return bounds.right - bounds.left;
}

bool CheckCompleteText(CandidateWindow &window, UINT dpi,
                       const std::wstring &text, bool selected, bool light,
                       const fengyu::CandidateAppearance &appearance) {
    const auto scale = [dpi](int value) {
        return fengyu::ScaleDip(value, static_cast<int>(dpi));
    };
    const auto metrics = fengyu::ResolveCandidateMetrics(appearance);
    const int expected_height =
        scale(metrics.panel_padding * 2 + metrics.item_height);
    Bitmap actual(2048, expected_height);
    const int width = CandidateWindowTestAccess::Prepare(
        window, actual.dc, dpi, {{text, L""}}, selected ? 0 : 1, 1,
        light ? CandidateWindowTheme::Light : CandidateWindowTheme::Dark,
        appearance);
    CandidateWindowTestAccess::Paint(window, actual.dc);

    // Independent reference: render the whole phrase using the same dual-font
    // runs in a generously sized rectangle, without ellipsis.
    Bitmap reference(2048, expected_height);
    const COLORREF background = light
        ? (selected ? RGB(0xE4, 0xED, 0xF1) : RGB(0xFA, 0xFA, 0xF8))
        : (selected ? RGB(0x33, 0x43, 0x4D) : RGB(0x25, 0x26, 0x29));
    const COLORREF foreground = light
        ? (selected ? RGB(0x16, 0x3F, 0x55) : RGB(0x1F, 0x20, 0x23))
        : (selected ? RGB(0xE3, 0xEE, 0xF4) : RGB(0xEC, 0xED, 0xEF));
    RECT background_rect{0, 0, reference.width, reference.height};
    HBRUSH brush = CreateSolidBrush(background);
    FillRect(reference.dc, &background_rect, brush);
    DeleteObject(brush);

    HFONT cn_primary = CreateFontW(
        -scale(metrics.primary_font_size), 0, 0, 0, FW_NORMAL, FALSE, FALSE,
        FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
        appearance.chinese_font.c_str());
    HFONT en_primary = CreateFontW(
        -scale(metrics.primary_font_size), 0, 0, 0, FW_NORMAL, FALSE, FALSE,
        FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
        appearance.english_font.c_str());
    HFONT number = CreateFontW(
        -scale(metrics.secondary_font_size), 0, 0, 0,
        selected ? FW_SEMIBOLD : FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
        appearance.english_font.c_str());

    const int number_width = MeasureRefRun(reference.dc, number, L"1", 1);
    const int top = scale(metrics.panel_padding);
    const int bottom = expected_height - scale(metrics.panel_padding);
    const int left = scale(metrics.panel_padding) +
                     scale(metrics.item_padding_x) + number_width +
                     scale(metrics.index_gap);

    SetBkMode(reference.dc, TRANSPARENT);
    SetTextColor(reference.dc, foreground);
    const auto runs = fengyu::SplitFontRuns(text);
    int cursor = left;
    for (const auto &run : runs) {
        HFONT font = run.script == fengyu::FontScript::English ? en_primary
                                                               : cn_primary;
        const wchar_t *ptr = text.c_str() + run.offset;
        const int len = static_cast<int>(run.length);
        const int rw = MeasureRefRun(reference.dc, font, ptr, len);
        HGDIOBJ old = SelectObject(reference.dc, font);
        RECT rect{cursor, top, cursor + rw, bottom};
        DrawTextW(reference.dc, ptr, len, &rect,
                  DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        SelectObject(reference.dc, old);
        cursor += rw;
    }
    const int total_text_width = cursor - left;

    DeleteObject(number);
    DeleteObject(en_primary);
    DeleteObject(cn_primary);
    GdiFlush();

    bool matches =
        left + total_text_width <= width - scale(metrics.item_padding_x);
    int expected_ink = 0, actual_ink = 0;
    for (int y = top; y < bottom; ++y) {
        for (int x = left; x < left + total_text_width; ++x) {
            const bool expected = reference.IsInk(x, y, light);
            const bool observed = actual.IsInk(x, y, light);
            expected_ink += expected;
            actual_ink += observed;
            if (expected != observed) matches = false;
        }
    }
    if (!matches || expected_ink == 0) {
        std::fwprintf(
            stderr,
            L"Candidate clipped: dpi=%u selected=%d light=%d text=%ls width=%d ink=%d/%d\n",
            dpi, selected, light, text.c_str(), width, actual_ink, expected_ink);
        return false;
    }
    return true;
}

bool CheckVerticalAndHitTest(CandidateWindow &window) {
    fengyu::CandidateAppearance app;
    app.layout = fengyu::CandidateLayoutDirection::Vertical;
    app.density = fengyu::CandidateDensity::Compact;
    app.corner_radius = 12;
    app.panel_padding = 6;

    const std::vector<CandidateWindowItem> items = {
        {L"风语", L"fy"},
        {L"VSCode输入法", L"vsc"},
        {L"中华人民共和国", L""},
    };
    Bitmap surface(800, 400);
    const int width = CandidateWindowTestAccess::Prepare(
        window, surface.dc, 96, items, 1, 3, CandidateWindowTheme::Light, app);
    const int height = CandidateWindowTestAccess::Height(window);
    if (width <= 0 || height <= 0) return false;
    CandidateWindowTestAccess::Paint(window, surface.dc);

    // Hit-testing items 0, 1, 2 vertically stacked.
    const auto h0 = window.HitTest(20, 12);
    const auto h1 = window.HitTest(20, 38);
    const auto h2 = window.HitTest(20, 64);
    const auto hp = window.HitTest(16, height - 14);
    const auto hn = window.HitTest(width - 16, height - 14);
    if (h0.kind != fengyu::CandidateHitKind::Item || h0.index != 0) return false;
    if (h1.kind != fengyu::CandidateHitKind::Item || h1.index != 1) return false;
    if (h2.kind != fengyu::CandidateHitKind::Item || h2.index != 2) return false;
    if (hp.kind != fengyu::CandidateHitKind::PrevPage) return false;
    if (hn.kind != fengyu::CandidateHitKind::NextPage) return false;
    return true;
}

int wmain() {
    CandidateWindow window;
    if (!window.Create(GetModuleHandleW(nullptr))) return 1;
    int failures = 0;

    const fengyu::CandidateAppearance default_app{};
    for (UINT dpi : {96u, 120u, 144u, 192u, 240u}) {
        for (bool selected : {false, true}) {
            for (bool light : {false, true}) {
                for (const auto *text : {
                         L"母亲", L"为什么", L"中华人民共和国",
                         L"VSCode输入法123",
                         L"这是一条超过原有单项宽度限制的自定义词组"}) {
                    if (!CheckCompleteText(window, dpi, text, selected, light,
                                           default_app)) {
                        ++failures;
                    }
                }
            }
        }
    }

    // Custom fonts + compact density pixel parity.
    fengyu::CandidateAppearance custom_app;
    custom_app.chinese_font = L"Microsoft YaHei UI";
    custom_app.english_font = L"Consolas";
    custom_app.density = fengyu::CandidateDensity::Compact;
    custom_app.panel_padding = 6;
    custom_app.corner_radius = 4;
    if (!CheckCompleteText(window, 96, L"GitHub风语2026", true, false,
                           custom_app)) {
        ++failures;
    }

    if (!CheckVerticalAndHitTest(window)) {
        std::fwprintf(stderr, L"CheckVerticalAndHitTest failed\n");
        ++failures;
    }
    return failures == 0 ? 0 : 1;
}
