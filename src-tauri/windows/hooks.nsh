; Jotter 安装前钩子
;
; 背景：本应用点关闭按钮只是隐藏到系统托盘，进程仍在运行，jotter.exe 被占用。
; Tauri 默认用 Restart Manager 检测占用，对托盘常驻/已隐藏窗口的程序容易漏判，
; 于是安装程序在释放文件时报 "Error opening file for writing: ...\jotter.exe"。
; 这里在写文件之前先把旧进程结束掉，保证升级不会被自己挡住。

!macro NSIS_HOOK_PREINSTALL
  DetailPrint "正在关闭已运行的 Jotter…"
  nsExec::Exec 'taskkill /F /IM jotter.exe'
  Pop $0
  ; 给文件句柄释放留一点时间，避免立刻写文件仍被占用
  Sleep 800
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  ; 卸载同理：进程在跑时 uninstall.exe 可能删不掉 jotter.exe
  nsExec::Exec 'taskkill /F /IM jotter.exe'
  Pop $0
  Sleep 500
!macroend
