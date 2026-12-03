#include "CandidateWindow.h"
#ifdef _WIN32
#include <dwmapi.h>

#include <algorithm>
#include <numeric>
#include <string_view>

#ifdef min
#undef min
#endif
#ifdef max
#undef max
#endif

namespace {
constexpr wchar_t kWindowClass[] = L"WindWhisperCandidateWindow";

// Values mirror docs/DESIGN_SYSTEM.md. The window is a flat surface with a
// single highlight block; no gradients, sheens or accent bars.
struct ThemePalette {
    COLORREF surface;
    COLORREF border;
    COLORREF text;
    COLORREF secondary;
    COLORREF tertiary;
    COLORREF accent;
    COLORREF highlight;
    COLORREF highlight_text;
};

constexpr ThemePalette kLightPalette{
    RGB(0xFA, 0xFA, 0xF8), RGB(0xDE, 0xDE, 0xD9), RGB(0x1F, 0x20, 0x23),
    RGB(0x6E, 0x70, 0x76), RGB(0x85, 0x87, 0x8D), RGB(0x2F, 0x6B, 0x8A),
    RGB(0xE4, 0xED, 0xF1), RGB(0x16, 0x3F, 0x55)};
constexpr ThemePalette kDarkPalette{
    RGB(0x25, 0x26, 0x29), RGB(0x3A, 0x3C, 0x40), RGB(0xEC, 0xED, 0xEF),
    RGB(0x9A, 0x9D, 0xA3), RGB(0x7E, 0x81, 0x87), RGB(0x86, 0xB6, 0xCF),
    RGB(0x33, 0x43, 0x4D), RGB(0xE3, 0xEE, 0xF4)};

// Defined locally so the code builds with SDKs older than Windows 11.
constexpr DWORD kDwmWindowCornerPreference = 33;
constexpr DWORD kDwmBorderColor = 34;
constexpr DWORD kDwmCornerDoNotRound = 1;
constexpr DWORD kDwmCornerRound = 2;
constexpr DWORD kDwmCornerRoundSmall = 3;

bool HighContrastEnabled() {
    HIGHCONTRASTW contrast{sizeof(contrast)};
    return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast),
                                 &contrast, 0) &&
           (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0;
}

ThemePalette ResolvePalette(CandidateWindowTheme theme) {
    if (HighContrastEnabled()) {
        return ThemePalette{
            GetSysColor(COLOR_WINDOW),        GetSysColor(COLOR_WINDOWTEXT),
            GetSysColor(COLOR_WINDOWTEXT),    GetSysColor(COLOR_WINDOWTEXT),
            GetSysColor(COLOR_GRAYTEXT),      GetSysColor(COLOR_HIGHLIGHTTEXT),
            GetSysColor(COLOR_HIGHLIGHT),     GetSysColor(COLOR_HIGHLIGHTTEXT)};
    }
    return theme == CandidateWindowTheme::Light ? kLightPalette : kDarkPalette;
}

int Scale(int value, UINT dpi) {
    return fengyu::ScaleDip(value, static_cast<int>(dpi));
}

HFONT CreateUiFont(UINT dpi, int logical_height, int weight,
                   const std::wstring &face) {
    const wchar_t *effective_face =
        face.empty() ? L"Microsoft YaHei UI" : face.c_str();
    return CreateFontW(
        -Scale(logical_height, dpi), 0, 0, 0, weight, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, effective_face);
}

int MeasureRunWidth(HDC dc, HFONT font, const wchar_t *text, int length) {
    if (!text || length <= 0) return 0;
    HGDIOBJ previous = SelectObject(dc, font);
    RECT bounds{};
    // Measure with the same formatting API used to paint (including fallback
    // fonts and glyph overhang), so a fitting word never becomes an ellipsis.
    DrawTextW(dc, text, length, &bounds,
              DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
    SelectObject(dc, previous);
    return bounds.right - bounds.left;
}

int MeasureMixedTextWidth(HDC dc, HFONT chinese_font, HFONT english_font,
                          std::wstring_view text) {
    if (text.empty()) return 0;
    const auto runs = fengyu::SplitFontRuns(text);
    int total = 0;
    for (const auto &run : runs) {
        HFONT font =
            run.script == fengyu::FontScript::English ? english_font : chinese_font;
        total += MeasureRunWidth(dc, font, text.data() + run.offset,
                                 static_cast<int>(run.length));
    }
    return total;
}

void DrawMixedTextIn(HDC dc, HFONT chinese_font, HFONT english_font,
                     COLORREF color, std::wstring_view text, RECT rect,
                     bool end_ellipsis) {
    if (text.empty() || rect.right <= rect.left) return;
    SetTextColor(dc, color);
    const auto runs = fengyu::SplitFontRuns(text);
    if (runs.size() == 1) {
        HFONT font = runs[0].script == fengyu::FontScript::English ? english_font
                                                                   : chinese_font;
        HGDIOBJ previous = SelectObject(dc, font);
        const UINT flags = DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX |
                           (end_ellipsis ? DT_END_ELLIPSIS : 0);
        DrawTextW(dc, text.data(), static_cast<int>(text.size()), &rect, flags);
        SelectObject(dc, previous);
        return;
    }

    int cursor_x = rect.left;
    for (size_t i = 0; i < runs.size(); ++i) {
        if (cursor_x >= rect.right) break;
        const auto &run = runs[i];
        HFONT font =
            run.script == fengyu::FontScript::English ? english_font : chinese_font;
        const wchar_t *ptr = text.data() + run.offset;
        const int len = static_cast<int>(run.length);
        const int run_width = MeasureRunWidth(dc, font, ptr, len);
        HGDIOBJ previous = SelectObject(dc, font);
        const bool is_last = (i + 1 == runs.size());
        const bool overflows =
            cursor_x + run_width > rect.right ||
            (!is_last && cursor_x + run_width >= rect.right);
        if (!overflows || !end_ellipsis) {
            RECT run_rect{cursor_x, rect.top,
                          (std::min)(rect.right, static_cast<LONG>(cursor_x + run_width)),
                          rect.bottom};
            DrawTextW(dc, ptr, len, &run_rect,
                      DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
            SelectObject(dc, previous);
            cursor_x += run_width;
        } else {
            RECT run_rect{cursor_x, rect.top, rect.right, rect.bottom};
            DrawTextW(dc, ptr, len, &run_rect,
                      DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX |
                          DT_END_ELLIPSIS);
            SelectObject(dc, previous);
            break;
        }
    }
}

void DrawSingleFontCentered(HDC dc, HFONT font, COLORREF color,
                            std::wstring_view text, RECT rect) {
    if (text.empty() || rect.right <= rect.left) return;
    HGDIOBJ previous = SelectObject(dc, font);
    SetTextColor(dc, color);
    DrawTextW(dc, text.data(), static_cast<int>(text.size()), &rect,
              DT_CENTER | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
    SelectObject(dc, previous);
}

void FillRoundRect(HDC dc, const RECT &rect, int diameter, COLORREF color) {
    HBRUSH brush = CreateSolidBrush(color);
    HPEN pen = CreatePen(PS_SOLID, 1, color);
    HGDIOBJ old_brush = SelectObject(dc, brush);
    HGDIOBJ old_pen = SelectObject(dc, pen);
    if (diameter <= 1) {
        FillRect(dc, &rect, brush);
    } else {
        RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom, diameter,
                  diameter);
    }
    SelectObject(dc, old_pen);
    SelectObject(dc, old_brush);
    DeleteObject(pen);
    DeleteObject(brush);
}

void StrokeRoundRect(HDC dc, const RECT &rect, int diameter, COLORREF color) {
    HPEN pen = CreatePen(PS_SOLID, 1, color);
    HGDIOBJ old_brush = SelectObject(dc, GetStockObject(NULL_BRUSH));
    HGDIOBJ old_pen = SelectObject(dc, pen);
    if (diameter <= 1) {
        HBRUSH border = CreateSolidBrush(color);
        FrameRect(dc, &rect, border);
        DeleteObject(border);
    } else {
        RoundRect(dc, rect.left, rect.top, rect.right, rect.bottom, diameter,
                  diameter);
    }
    SelectObject(dc, old_pen);
    SelectObject(dc, old_brush);
    DeleteObject(pen);
}

RECT ToWinRect(const fengyu::LayoutRect &r) {
    return RECT{r.left, r.top, r.right, r.bottom};
}

std::wstring PageLabel(size_t page, size_t page_count) {
    return std::to_wstring(page + 1) + L"/" + std::to_wstring(page_count);
}
}  // namespace

void CandidateWindow::EnsureFonts() const {
    const UINT effective_dpi = dpi_ == 0 ? 96 : dpi_;
    const fengyu::CandidateAppearance normalized =
        fengyu::NormalizeCandidateAppearance(appearance_);
    if (fonts_.dpi == effective_dpi &&
        fonts_.chinese_face == normalized.chinese_font &&
        fonts_.english_face == normalized.english_font &&
        fonts_.density == normalized.density && fonts_.chinese_primary &&
        fonts_.english_primary) {
        return;
    }
    const fengyu::CandidateMetrics metrics =
        fengyu::ResolveCandidateMetrics(normalized);
    fonts_.dpi = effective_dpi;
    fonts_.chinese_face = normalized.chinese_font;
    fonts_.english_face = normalized.english_font;
    fonts_.density = normalized.density;
    fonts_.chinese_primary.Reset(CreateUiFont(
        effective_dpi, metrics.primary_font_size, FW_NORMAL,
        normalized.chinese_font));
    fonts_.english_primary.Reset(CreateUiFont(
        effective_dpi, metrics.primary_font_size, FW_NORMAL,
        normalized.english_font));
    fonts_.chinese_secondary.Reset(CreateUiFont(
        effective_dpi, metrics.secondary_font_size, FW_NORMAL,
        normalized.chinese_font));
    fonts_.english_secondary.Reset(CreateUiFont(
        effective_dpi, metrics.secondary_font_size, FW_NORMAL,
        normalized.english_font));
    fonts_.chinese_index_bold.Reset(CreateUiFont(
        effective_dpi, metrics.secondary_font_size, FW_SEMIBOLD,
        normalized.chinese_font));
    fonts_.english_index_bold.Reset(CreateUiFont(
        effective_dpi, metrics.secondary_font_size, FW_SEMIBOLD,
        normalized.english_font));
    fonts_.arrows.Reset(CreateUiFont(
        effective_dpi, metrics.arrow_font_size, FW_NORMAL,
        normalized.english_font));
}

void CandidateWindow::SetTheme(CandidateWindowTheme theme) {
    theme_ = theme;
    if (hwnd_) {
        ApplyFrameStyle(layout_.width, layout_.height);
        if (IsWindowVisible(hwnd_)) InvalidateRect(hwnd_, nullptr, FALSE);
    }
}

void CandidateWindow::SetAppearance(
    const fengyu::CandidateAppearance &appearance) {
    appearance_ = fengyu::NormalizeCandidateAppearance(appearance);
    if (hwnd_) {
        ApplyFrameStyle(layout_.width, layout_.height);
        if (IsWindowVisible(hwnd_)) InvalidateRect(hwnd_, nullptr, FALSE);
    }
}

void CandidateWindow::SetActionCallbacks(std::function<void(size_t)> on_select,
                                         std::function<void(int)> on_page) {
    on_select_ = std::move(on_select);
    on_page_ = std::move(on_page);
}

bool CandidateWindow::Create(HINSTANCE instance, HWND owner) {
    if (hwnd_ && !IsWindow(hwnd_)) hwnd_ = nullptr;
    if (hwnd_ && GetWindow(hwnd_, GW_OWNER) != owner) {
        // Establish ownership at creation, as in the Windows IME sample.
        Hide();
        DestroyWindow(hwnd_);
        hwnd_ = nullptr;
        custom_rgn_applied_ = false;
        last_rgn_width_ = 0;
        last_rgn_height_ = 0;
        last_rgn_radius_ = -1;
    }
    if (hwnd_) {
        return true;
    }
    last_error_ = ERROR_SUCCESS;
    WNDCLASSW window_class{};
    window_class.style = CS_IME | CS_DROPSHADOW;
    window_class.lpfnWndProc = &CandidateWindow::WndProc;
    window_class.hInstance = instance;
    window_class.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    window_class.hbrBackground = nullptr;
    window_class.lpszClassName = kWindowClass;
    if (!RegisterClassW(&window_class) &&
        GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        last_error_ = GetLastError();
        return false;
    }
    hwnd_ = CreateWindowExW(
        WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST, kWindowClass,
        L"WindWhisper candidates", WS_POPUP | WS_CLIPSIBLINGS, 0, 0, 1, 1,
        owner, nullptr, instance, this);
    if (!hwnd_) {
        last_error_ = GetLastError();
        return false;
    }
    ApplyFrameStyle(0, 0);
    return true;
}

// Windows 11 draws antialiased rounded corners and the border through DWM for
// standard radii (0..10). For larger custom radii or Windows 10 (where DWM
// rejects the attribute), we apply a GDI rounded window region and paint a
// matching rounded border ourselves.
void CandidateWindow::ApplyFrameStyle(int width, int height) {
    if (!hwnd_) return;
    int effective_radius = fengyu::ClampCornerRadius(appearance_.corner_radius);
    if (HighContrastEnabled()) {
        effective_radius = (std::min)(effective_radius, 6);
    }

    const bool prefer_dwm = effective_radius <= 10;
    DWORD corner = kDwmCornerDoNotRound;
    if (prefer_dwm && effective_radius > 0) {
        corner = effective_radius <= 5 ? kDwmCornerRoundSmall : kDwmCornerRound;
    }

    const bool dwm_ok = SUCCEEDED(DwmSetWindowAttribute(
        hwnd_, kDwmWindowCornerPreference, &corner, sizeof(corner)));
    dwm_frame_ = dwm_ok && prefer_dwm;
    if (dwm_frame_) {
        const COLORREF border = ResolvePalette(theme_).border;
        DwmSetWindowAttribute(hwnd_, kDwmBorderColor, &border, sizeof(border));
        if (custom_rgn_applied_) {
            SetWindowRgn(hwnd_, nullptr, FALSE);
            custom_rgn_applied_ = false;
            last_rgn_width_ = 0;
            last_rgn_height_ = 0;
            last_rgn_radius_ = -1;
        }
        return;
    }

    if (effective_radius > 0 && width > 0 && height > 0) {
        if (!custom_rgn_applied_ || last_rgn_width_ != width ||
            last_rgn_height_ != height || last_rgn_radius_ != effective_radius) {
            const int diameter = Scale(effective_radius * 2, dpi_);
            HRGN region = CreateRoundRectRgn(0, 0, width + 1, height + 1,
                                             diameter, diameter);
            if (region) {
                if (SetWindowRgn(hwnd_, region, TRUE) != 0) {
                    // On success, the system owns `region`; do NOT delete it.
                    custom_rgn_applied_ = true;
                    last_rgn_width_ = width;
                    last_rgn_height_ = height;
                    last_rgn_radius_ = effective_radius;
                } else {
                    DeleteObject(region);
                }
            }
        }
    } else if (custom_rgn_applied_) {
        SetWindowRgn(hwnd_, nullptr, TRUE);
        custom_rgn_applied_ = false;
        last_rgn_width_ = 0;
        last_rgn_height_ = 0;
        last_rgn_radius_ = -1;
    }
}

CandidateWindow::~CandidateWindow() {
    if (hwnd_) {
        Hide();
        DestroyWindow(hwnd_);
        hwnd_ = nullptr;
    }
}

// Natural widths of each candidate's number, text, and comment; ShowAt and
// Paint share the exact same font set and per-run measurement.
std::vector<fengyu::CandidateItemMeasure> CandidateWindow::MeasureItems(
    HDC dc) const {
    EnsureFonts();
    std::vector<fengyu::CandidateItemMeasure> measures;
    measures.reserve(items_.size());
    for (size_t index = 0; index < items_.size(); ++index) {
        const auto &item = items_[index];
        const std::wstring number = std::to_wstring(index + 1);
        // Highlighted indices are semibold and can be wider than regular
        // indices. Reserve both widths so highlighting never shifts text.
        const int regular_num = MeasureMixedTextWidth(
            dc, fonts_.chinese_secondary.get(), fonts_.english_secondary.get(),
            number);
        const int bold_num = MeasureMixedTextWidth(
            dc, fonts_.chinese_index_bold.get(), fonts_.english_index_bold.get(),
            number);
        fengyu::CandidateItemMeasure m{};
        m.number_width = (std::max)(regular_num, bold_num);
        m.text_width = MeasureMixedTextWidth(
            dc, fonts_.chinese_primary.get(), fonts_.english_primary.get(),
            item.text);
        if (!item.comment.empty()) {
            m.comment_width = MeasureMixedTextWidth(
                dc, fonts_.chinese_secondary.get(),
                fonts_.english_secondary.get(), item.comment);
        }
        measures.push_back(m);
    }
    return measures;
}

void CandidateWindow::ShowAt(
    POINT point, UINT dpi, const std::vector<CandidateWindowItem> &items,
    size_t highlighted, size_t page, size_t page_count) {
    if (!hwnd_) {
        last_error_ = ERROR_INVALID_WINDOW_HANDLE;
        return;
    }
    const bool was_visible = IsWindowVisible(hwnd_) != FALSE;
    last_error_ = ERROR_SUCCESS;
    dpi_ = dpi == 0 ? 96 : dpi;
    highlighted_ = highlighted;
    page_ = page;
    page_count_ = page_count;
    items_ = items;

    std::vector<fengyu::CandidateItemMeasure> measures;
    HDC dc = GetDC(hwnd_);
    if (dc) {
        measures = MeasureItems(dc);
        ReleaseDC(hwnd_, dc);
    }

    MONITORINFO monitor_info{sizeof(monitor_info)};
    GetMonitorInfoW(MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST),
                    &monitor_info);
    const fengyu::LayoutRect work_area{
        monitor_info.rcWork.left, monitor_info.rcWork.top,
        monitor_info.rcWork.right, monitor_info.rcWork.bottom};
    const fengyu::LayoutPoint anchor{point.x, point.y};

    layout_ = fengyu::ComputeCandidateLayout(
        appearance_, static_cast<int>(dpi_), measures, page_count_, work_area,
        anchor);

    ApplyFrameStyle(layout_.width, layout_.height);
    if (!SetWindowPos(hwnd_, HWND_TOPMOST, layout_.window_rect.left,
                      layout_.window_rect.top, layout_.width, layout_.height,
                      SWP_NOACTIVATE | SWP_SHOWWINDOW)) {
        last_error_ = GetLastError();
        return;
    }
    NotifyWinEvent(was_visible ? EVENT_OBJECT_IME_CHANGE : EVENT_OBJECT_IME_SHOW,
                   hwnd_, OBJID_CLIENT, CHILDID_SELF);
    InvalidateRect(hwnd_, nullptr, FALSE);
}

void CandidateWindow::Hide() {
    if (hwnd_) {
        const bool was_visible = IsWindowVisible(hwnd_) != FALSE;
        ShowWindow(hwnd_, SW_HIDE);
        if (was_visible) {
            NotifyWinEvent(EVENT_OBJECT_IME_HIDE, hwnd_, OBJID_CLIENT,
                           CHILDID_SELF);
        }
        items_.clear();
        layout_ = {};
    }
}

fengyu::CandidateHitResult CandidateWindow::HitTest(int client_x,
                                                    int client_y) const {
    return fengyu::HitTestCandidateLayout(layout_, client_x, client_y);
}

void CandidateWindow::Paint(HDC dc) {
    EnsureFonts();
    const ThemePalette palette = ResolvePalette(theme_);
    const fengyu::CandidateMetrics metrics =
        fengyu::ResolveCandidateMetrics(appearance_);
    RECT client{};
    GetClientRect(hwnd_, &client);
    const int client_w =
        static_cast<int>((std::max)(LONG{1}, client.right - client.left));
    const int client_h =
        static_cast<int>((std::max)(LONG{1}, client.bottom - client.top));

    HDC buffer = CreateCompatibleDC(dc);
    if (!buffer) return;
    ScopedGdiHandle<HBITMAP> bitmap(CreateCompatibleBitmap(dc, client_w, client_h));
    if (!bitmap) {
        DeleteDC(buffer);
        return;
    }
    HGDIOBJ old_bitmap = SelectObject(buffer, bitmap.get());

    ScopedGdiHandle<HBRUSH> surface(CreateSolidBrush(palette.surface));
    FillRect(buffer, &client, surface.get());
    if (!dwm_frame_) {
        int effective_radius = metrics.corner_radius;
        if (HighContrastEnabled()) {
            effective_radius = (std::min)(effective_radius, 6);
        }
        StrokeRoundRect(buffer, client, Scale(effective_radius * 2, dpi_),
                        palette.border);
    }

    SetBkMode(buffer, TRANSPARENT);
    const int item_pad_x = Scale(metrics.item_padding_x, dpi_);
    const int index_gap = Scale(metrics.index_gap, dpi_);
    const int comment_gap = Scale(metrics.comment_gap, dpi_);
    const int highlight_diameter = Scale(metrics.highlight_radius * 2, dpi_);

    const size_t count = (std::min)(items_.size(), layout_.item_rects.size());
    for (size_t index = 0; index < count; ++index) {
        const auto &item = items_[index];
        const bool highlighted = index == highlighted_;
        const RECT cell = ToWinRect(layout_.item_rects[index]);
        if (cell.right <= cell.left || cell.bottom <= cell.top) continue;

        if (highlighted) {
            FillRoundRect(buffer, cell, highlight_diameter, palette.highlight);
        }

        const std::wstring number = std::to_wstring(index + 1);
        HFONT num_cn = highlighted ? fonts_.chinese_index_bold.get()
                                   : fonts_.chinese_secondary.get();
        HFONT num_en = highlighted ? fonts_.english_index_bold.get()
                                   : fonts_.english_secondary.get();
        const int number_width =
            MeasureMixedTextWidth(buffer, num_cn, num_en, number);
        RECT number_rect = cell;
        number_rect.left += item_pad_x;
        number_rect.right =
            (std::min)(cell.right, static_cast<LONG>(number_rect.left + number_width));
        DrawMixedTextIn(buffer, num_cn, num_en,
                        highlighted ? palette.accent : palette.tertiary, number,
                        number_rect, false);

        // The candidate keeps priority; the comment follows directly and
        // is the first to be cut when the cell is narrow.
        const int content_left = number_rect.right + index_gap;
        const int content_right = cell.right - item_pad_x;
        const int text_width = MeasureMixedTextWidth(
            buffer, fonts_.chinese_primary.get(), fonts_.english_primary.get(),
            item.text);
        RECT text_rect{
            content_left, cell.top,
            item.comment.empty()
                ? content_right
                : (std::min)(content_right, content_left + text_width),
            cell.bottom};
        DrawMixedTextIn(buffer, fonts_.chinese_primary.get(),
                        fonts_.english_primary.get(),
                        highlighted ? palette.highlight_text : palette.text,
                        item.text, text_rect, true);

        if (!item.comment.empty()) {
            RECT comment_rect{text_rect.right + comment_gap, cell.top,
                              content_right, cell.bottom};
            DrawMixedTextIn(buffer, fonts_.chinese_secondary.get(),
                            fonts_.english_secondary.get(), palette.secondary,
                            item.comment, comment_rect, true);
        }
    }

    if (layout_.has_pager && page_count_ > 1) {
        const RECT divider = ToWinRect(layout_.pager_divider_rect);
        ScopedGdiHandle<HBRUSH> divider_brush(CreateSolidBrush(palette.border));
        FillRect(buffer, &divider, divider_brush.get());

        DrawSingleFontCentered(
            buffer, fonts_.arrows.get(),
            page_ > 0 ? palette.secondary : palette.tertiary, L"‹",
            ToWinRect(layout_.pager_prev_rect));
        DrawSingleFontCentered(
            buffer, fonts_.english_secondary.get(), palette.secondary,
            PageLabel(page_, page_count_), ToWinRect(layout_.pager_label_rect));
        DrawSingleFontCentered(
            buffer, fonts_.arrows.get(),
            page_ + 1 < page_count_ ? palette.secondary : palette.tertiary, L"›",
            ToWinRect(layout_.pager_next_rect));
    }

    BitBlt(dc, 0, 0, client_w, client_h, buffer, 0, 0, SRCCOPY);
    SelectObject(buffer, old_bitmap);
    DeleteDC(buffer);
}

LRESULT CALLBACK CandidateWindow::WndProc(
    HWND window, UINT message, WPARAM w_param, LPARAM l_param) {
    auto *self = reinterpret_cast<CandidateWindow *>(
        GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto *create = reinterpret_cast<const CREATESTRUCTW *>(l_param);
        self = static_cast<CandidateWindow *>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(self));
        self->hwnd_ = window;
    }
    if (self && message == WM_PAINT) {
        PAINTSTRUCT paint{};
        HDC dc = BeginPaint(window, &paint);
        self->Paint(dc);
        EndPaint(window, &paint);
        return 0;
    }
    if (self && (message == WM_SETTINGCHANGE || message == WM_SYSCOLORCHANGE)) {
        self->ApplyFrameStyle(self->layout_.width, self->layout_.height);
        InvalidateRect(window, nullptr, FALSE);
    }
    if (message == WM_MOUSEACTIVATE) {
        return MA_NOACTIVATE;
    }
    if (self && message == WM_LBUTTONDOWN) {
        const int x = static_cast<int>(static_cast<short>(LOWORD(l_param)));
        const int y = static_cast<int>(static_cast<short>(HIWORD(l_param)));
        const auto hit = self->HitTest(x, y);
        if (hit.kind == fengyu::CandidateHitKind::Item && self->on_select_) {
            self->on_select_(hit.index);
        } else if (hit.kind == fengyu::CandidateHitKind::PrevPage &&
                   self->on_page_) {
            self->on_page_(-1);
        } else if (hit.kind == fengyu::CandidateHitKind::NextPage &&
                   self->on_page_) {
            self->on_page_(1);
        }
        return 0;
    }
    if (message == WM_NCHITTEST) {
        if (self && (self->on_select_ || self->on_page_)) {
            return HTCLIENT;
        }
        return HTTRANSPARENT;
    }
    if (message == WM_ERASEBKGND) return 1;
    return DefWindowProcW(window, message, w_param, l_param);
}
#endif
