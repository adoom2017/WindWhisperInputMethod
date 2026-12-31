#pragma once
#ifdef _WIN32
#include <msctf.h>
#include <ctfutb.h>
#include <windows.h>

#include <filesystem>
#include <memory>
#include <optional>
#include <string>

#include "../CandidateWindow/CandidateLayout.h"
#include "../Settings/AppModeRules.h"
#include "../Settings/SettingsStore.h"
#include "FengYuGuids.h"
#include "WindowsKeyMapper.h"

class FengYuTextServiceState;
class FengYuLanguageBarButton;
struct FengYuContextSession;

class FengYuTextService final : public ITfTextInputProcessorEx,
                                public ITfKeyEventSink,
                                public ITfThreadMgrEventSink,
                                public ITfFunctionProvider {
public:
    FengYuTextService();
    virtual ~FengYuTextService();
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, void**) override;
    ULONG STDMETHODCALLTYPE AddRef() override;
    ULONG STDMETHODCALLTYPE Release() override;
    HRESULT STDMETHODCALLTYPE Activate(ITfThreadMgr*, TfClientId) override;
    HRESULT STDMETHODCALLTYPE Deactivate() override;
    HRESULT STDMETHODCALLTYPE ActivateEx(ITfThreadMgr*, TfClientId, DWORD) override;
    HRESULT STDMETHODCALLTYPE OnSetFocus(BOOL) override;
    HRESULT STDMETHODCALLTYPE OnTestKeyDown(ITfContext*, WPARAM, LPARAM, BOOL*) override;
    HRESULT STDMETHODCALLTYPE OnTestKeyUp(ITfContext*, WPARAM, LPARAM, BOOL*) override;
    HRESULT STDMETHODCALLTYPE OnKeyDown(ITfContext*, WPARAM, LPARAM, BOOL*) override;
    HRESULT STDMETHODCALLTYPE OnKeyUp(ITfContext*, WPARAM, LPARAM, BOOL*) override;
    HRESULT STDMETHODCALLTYPE OnPreservedKey(ITfContext*, REFGUID, BOOL*) override;
    HRESULT STDMETHODCALLTYPE OnInitDocumentMgr(ITfDocumentMgr*) override;
    HRESULT STDMETHODCALLTYPE OnUninitDocumentMgr(ITfDocumentMgr*) override;
    HRESULT STDMETHODCALLTYPE OnSetFocus(ITfDocumentMgr*, ITfDocumentMgr*) override;
    HRESULT STDMETHODCALLTYPE OnPushContext(ITfContext*) override;
    HRESULT STDMETHODCALLTYPE OnPopContext(ITfContext*) override;
    HRESULT STDMETHODCALLTYPE GetType(GUID*) override;
    HRESULT STDMETHODCALLTYPE GetDescription(BSTR*) override;
    HRESULT STDMETHODCALLTYPE GetFunction(REFGUID, REFIID, IUnknown**) override;
private:
    friend class FengYuLanguageBarButton;
    bool MapKey(ITfContext*, WPARAM, uint32_t*, uint32_t*) const;
    HRESULT ToggleInputMode(ITfContext*);
    HRESULT ToggleInputModeFromLanguageBar();
    void NoteHostKey(ITfContext*, WPARAM);
    HRESULT OpenAppearanceSettingsFromLanguageBar();
    HRESULT ManageCustomPhrasesFromLanguageBar();
    void SelectCandidateFromWindow(size_t index);
    void PageCandidatesFromWindow(int delta);
    bool ApplySnapshotToContext(ITfContext *context,
                                const std::shared_ptr<FengYuContextSession> &session);
    void CreateTranslationMarshalWindow();
    void DestroyTranslationMarshalWindow();
    bool TriggerCandidateTranslation(ITfContext *context);
    void RenderTranslationPicker(const std::shared_ptr<FengYuContextSession> &session);
    void ExitTranslationPicker(bool restore_candidates);
    bool HandleTranslationPickerKey(ITfContext *context, WPARAM virtual_key,
                                    bool is_test_only);
    void SelectTranslationItem(size_t visible_index);
    void PageTranslationPicker(int delta);
    static LRESULT CALLBACK TranslationMarshalWndProc(HWND window, UINT message,
                                                      WPARAM wparam, LPARAM lparam);
    void OnTranslationAsyncResult(LPARAM lparam);
    void ReloadAllSettings(bool apply_app_mode);
    void ReloadAppRulesIfChanged(bool force = false);
    void ApplyResolvedAppMode(bool allow_when_focused);
    void ReloadCustomPhrases();
    void RemoveContext(ITfContext*);
    void RemoveDocumentManager(ITfDocumentMgr*);
    void ConfigureInputMode(ITfContext*);
    void RegisterLanguageBarItem();
    void UnregisterLanguageBarItem();

    LONG refs_ = 1;
    ITfThreadMgr *thread_manager_ = nullptr;
    ITfKeystrokeMgr *keystroke_manager_ = nullptr;
    ITfLangBarItemMgr *language_bar_item_manager_ = nullptr;
    ITfLangBarItemButton *language_bar_item_ = nullptr;
    FengYuLanguageBarButton *language_bar_button_ = nullptr;
    ITfSource *thread_source_ = nullptr;
    TfClientId client_id_ = TF_CLIENTID_NULL;
    DWORD thread_event_sink_cookie_ = TF_INVALID_COOKIE;
    bool key_sink_advised_ = false;
    bool ascii_mode_ = false;
    bool full_width_ = false;
    FyPunctuationOptions punctuation_;
    bool auto_pair_punct_ = false;
    bool traditional_ = false;
    bool light_candidate_theme_ = false;
    bool remember_app_mode_ = true;
    bool had_focus_ = false;
    bool app_mode_applied_ = false;
    std::string current_process_;
    fengyu::AppModeRuleDocument app_rules_;
    std::optional<std::filesystem::file_time_type> app_rules_timestamp_;
    fengyu::CandidateAppearance appearance_;
    fengyu::TranslationSettings translation_settings_;
    HWND translation_marshal_hwnd_ = nullptr;
    struct TranslationPickerState;
    std::unique_ptr<TranslationPickerState> translation_picker_;
    FyShiftTapState shift_tap_;
    std::unique_ptr<FengYuTextServiceState> state_;
};
#endif
