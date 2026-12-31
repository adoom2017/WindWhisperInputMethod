if(WIN32)
  # System input hosts may not search the COM DLL's directory for dependencies.
  add_library(fy_engine_tsf STATIC ../../Core/src/fy_engine.cpp)
  target_include_directories(fy_engine_tsf PUBLIC ../../Core/include)
  target_compile_definitions(fy_engine_tsf PUBLIC FY_ENGINE_STATIC)
  set_property(TARGET fy_engine_tsf PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
  add_library(fy_tsf SHARED
    TSF/FengYuTextService.cpp
    TSF/FengYuResources.rc
    TSF/FengYuTextService.def
    TSF/WindowsKeyMapper.cpp
    TSF/WindowsTranslationClient.cpp
    TSF/InputModeIcon.cpp
    CandidateWindow/CandidateLayout.cpp
    CandidateWindow/CandidateWindow.cpp
    Settings/AppModeRules.cpp
    Settings/AppearanceSettingsDialog.cpp
    Settings/CustomPhraseEditor.cpp
    Settings/CustomPhraseStore.cpp
    Settings/CustomPhraseSync.cpp
    Settings/SettingsStore.cpp
    Settings/TranslationSecretStore.cpp)
  target_include_directories(fy_tsf PRIVATE ${CMAKE_CURRENT_LIST_DIR}/../../Core/include)
  target_link_libraries(fy_tsf PRIVATE fy_engine_tsf ole32 oleaut32 advapi32 user32 gdi32 comctl32 comdlg32 shell32 dwmapi uxtheme uuid winhttp crypt32)
  set_property(TARGET fy_tsf PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
  set_target_properties(fy_tsf PROPERTIES OUTPUT_NAME "fy_tsf")
  add_custom_command(TARGET fy_tsf POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
      $<TARGET_FILE:fy_engine>
      $<TARGET_FILE_DIR:fy_tsf>
  )

  add_executable(fy_tsf_factory_test TSF/FengYuComFactoryTest.cpp)
  target_link_libraries(fy_tsf_factory_test PRIVATE ole32 oleaut32 uuid)
  add_dependencies(fy_tsf_factory_test fy_tsf)
  add_test(NAME tsf_factory COMMAND fy_tsf_factory_test)
  set_tests_properties(tsf_factory PROPERTIES
    WORKING_DIRECTORY "$<TARGET_FILE_DIR:fy_tsf_factory_test>")

  add_executable(fy_windows_key_mapper_test TSF/WindowsKeyMapper.cpp TSF/WindowsKeyMapperTest.cpp)
  add_test(NAME windows_key_mapper COMMAND fy_windows_key_mapper_test)

  add_executable(fy_custom_phrase_store_test Settings/CustomPhraseStore.cpp Settings/CustomPhraseSync.cpp Settings/SettingsStore.cpp Settings/TranslationSecretStore.cpp Settings/AppModeRules.cpp CandidateWindow/CandidateLayout.cpp Settings/CustomPhraseStoreTest.cpp)
  target_link_libraries(fy_custom_phrase_store_test PRIVATE advapi32 ole32 crypt32)
  add_test(NAME custom_phrase_store COMMAND fy_custom_phrase_store_test)

  add_executable(fy_custom_phrase_sync_test Settings/CustomPhraseSync.cpp Settings/CustomPhraseSyncTest.cpp)
  add_test(NAME custom_phrase_sync COMMAND fy_custom_phrase_sync_test)

  add_executable(fy_app_mode_rules_test Settings/AppModeRules.cpp Settings/AppModeRulesTest.cpp)
  add_test(NAME app_mode_rules COMMAND fy_app_mode_rules_test)

  add_executable(fy_input_mode_icon_test TSF/InputModeIcon.cpp TSF/InputModeIconTest.cpp)
  target_link_libraries(fy_input_mode_icon_test PRIVATE user32 gdi32 advapi32)
  add_test(NAME input_mode_icon COMMAND fy_input_mode_icon_test)

  add_executable(fy_candidate_layout_test CandidateWindow/CandidateLayout.cpp CandidateWindow/CandidateLayoutTest.cpp)
  add_test(NAME candidate_layout COMMAND fy_candidate_layout_test)

  add_executable(fy_candidate_window_test CandidateWindow/CandidateLayout.cpp CandidateWindow/CandidateWindow.cpp CandidateWindow/CandidateWindowTest.cpp)
  target_link_libraries(fy_candidate_window_test PRIVATE user32 gdi32 dwmapi)
  add_test(NAME candidate_window COMMAND fy_candidate_window_test)

  # The registration helper is invoked several times by Windows Installer.
  # Build it as a GUI-subsystem executable so those background custom actions
  # never flash console windows during install, upgrade, or uninstall.
  add_executable(fy_tsf_registration WIN32 TSF/TsfRegistration.cpp)
  target_link_libraries(fy_tsf_registration PRIVATE ole32 advapi32 shell32 uuid)
endif()
