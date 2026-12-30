; An open CLI dashboard or daemon locks quotabar-cli.exe, which stalls an update halfway.
!macro QUOTABAR_STOP_CLI
  nsis_tauri_utils::KillProcessCurrentUser "quotabar-cli.exe"
  Pop $0
  Sleep 300
!macroend

!macro NSIS_HOOK_PREINSTALL
  !insertmacro QUOTABAR_STOP_CLI
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  !insertmacro QUOTABAR_STOP_CLI
!macroend

; The uninstaller only knows this version's files. Older ones would keep the folder behind.
!macro NSIS_HOOK_POSTUNINSTALL
  RMDir /r "$INSTDIR\resources\bundled_plugins"
  RMDir "$INSTDIR\resources"
  RMDir "$INSTDIR"
!macroend
