; Dover NSIS installer. Built on Windows / CI via:
;   makensis -DSTAGE=<dir> -DOUTFILE=<installer.exe> -DVERSION=<x.y.z> -DSHORT_VERSION=<x.y.z>
;            -DAPPID=<app id> -DICON=<dover.ico> dover.nsi
; STAGE holds dover.exe and the license notices (scripts/notices.txt), the same files as the zip.
; wizard.bmp (welcome and finish pages) and header.bmp sit beside this script, drawn at twice
; their 164 x 314 and 150 x 57 size so they stay sharp on high-DPI screens.
Unicode true
ManifestDPIAware true
SetCompressor /SOLID lzma

!include "MUI2.nsh"
!include "x64.nsh"
!include "WinVer.nsh"
!include "FileFunc.nsh"

!define APPNAME "Dover"
!ifndef VERSION
  !define VERSION "0.0.0"
!endif
!ifndef SHORT_VERSION
  !define SHORT_VERSION "0.0.0"
!endif
; The registry keys are named by the app id; the name people see stays APPNAME.
!ifndef APPID
  !define APPID "app.usedover.dover.dev"
!endif
!define UNINST "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APPID}"
; The description every shortcut this installer makes carries, how it knows its own (IsOurs).
!define LNK_MARK "${APPID}"
; Before 2.0 the keys were named "Dover".
!define OLD_UNINST "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APPNAME}"

Name "${APPNAME}"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES64\${APPNAME}"
InstallDirRegKey HKLM "Software\${APPID}" "InstallDir"
RequestExecutionLevel admin
BrandingText "${APPNAME} ${VERSION}"
ShowInstDetails hide
ShowUninstDetails hide

VIProductVersion "${SHORT_VERSION}.0"
VIAddVersionKey "ProductName" "${APPNAME}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "FileDescription" "${APPNAME} installer"
VIAddVersionKey "CompanyName" "Qoinly"

!ifdef ICON
  !define MUI_ICON "${ICON}"
  !define MUI_UNICON "${ICON}"
!endif
!define MUI_ABORTWARNING
!define MUI_WELCOMEFINISHPAGE_BITMAP "wizard.bmp"
!define MUI_UNWELCOMEFINISHPAGE_BITMAP "wizard.bmp"
!define MUI_HEADERIMAGE
!define MUI_HEADERIMAGE_RIGHT
!define MUI_HEADERIMAGE_BITMAP "header.bmp"
!define MUI_HEADERIMAGE_UNBITMAP "header.bmp"

!define MUI_WELCOMEPAGE_TITLE "Install ${APPNAME}"
!define MUI_WELCOMEPAGE_TEXT "This installs ${APPNAME} ${VERSION} on this computer.$\r$\n$\r$\nIf ${APPNAME} is open, close it first, then select Next."
!insertmacro MUI_PAGE_WELCOME
!define MUI_DIRECTORYPAGE_TEXT_TOP "${APPNAME} installs in a folder inside Program Files, where only administrators can change it. To use another folder there, select Browse."
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES

!define MUI_FINISHPAGE_TITLE "${APPNAME} is installed"
!define MUI_FINISHPAGE_TEXT "Find ${APPNAME} in the Start menu any time."
!define MUI_FINISHPAGE_RUN
!define MUI_FINISHPAGE_RUN_TEXT "Open ${APPNAME}"
!define MUI_FINISHPAGE_RUN_FUNCTION OpenApp
!define MUI_FINISHPAGE_SHOWREADME
!define MUI_FINISHPAGE_SHOWREADME_TEXT "Add a shortcut to the desktop"
!define MUI_FINISHPAGE_SHOWREADME_FUNCTION DesktopShortcut
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "${APPNAME} needs a 64-bit version of Windows."
    Abort
  ${EndIf}
  ${IfNot} ${AtLeastWin10}
    MessageBox MB_ICONSTOP "${APPNAME} needs Windows 10 or later."
    Abort
  ${EndIf}
  SetRegView 64
  ; InstallDirRegKey reads the 32-bit view before this runs, so the folder of an earlier install
  ; is read again here.
  ; An earlier folder outside Program Files (older builds allowed one) is not offered again.
  ReadRegStr $0 HKLM "Software\${APPID}" "InstallDir"
  StrCmp $0 "" done
  StrCpy $3 $INSTDIR
  StrCpy $INSTDIR $0
  Call CheckInstDir
  StrCmp $R0 "ok" done
    StrCpy $INSTDIR $3
  done:
FunctionEnd

; Only inside Program Files, which ordinary users cannot write: anywhere else a user could swap
; dover.exe or uninstall.exe for their own and have it run by someone else, or as administrator.
; The section checks again, since a silent install (/S /D=...) never shows the folder page.
; $R0 is "ok" when $INSTDIR is a folder inside Program Files (not Program Files itself) with no
; ".." that climbs back out of it.
Function CheckInstDir
  StrCpy $R0 "bad"
  StrLen $1 "$PROGRAMFILES64\"
  StrCpy $0 "$INSTDIR\" $1
  StrCmp $0 "$PROGRAMFILES64\" 0 checked
  StrLen $2 "$INSTDIR\"
  IntCmp $2 $1 checked checked
  StrCpy $2 0
  loop:
    StrCpy $0 "$INSTDIR" 2 $2
    StrCmp $0 "" fine
    StrCmp $0 ".." checked
    IntOp $2 $2 + 1
    Goto loop
  fine:
  StrCpy $R0 "ok"
  checked:
FunctionEnd

Function .onVerifyInstDir
  Call CheckInstDir
  StrCmp $R0 "ok" +2
    Abort
FunctionEnd

Function un.onInit
  SetRegView 64
FunctionEnd

; The installer runs as administrator. Opening Dover through Explorer starts it as the signed-in
; user instead, so the app never runs elevated.
Function OpenApp
  Exec '"$WINDIR\explorer.exe" "$INSTDIR\dover.exe"'
FunctionEnd

Function DesktopShortcut
  SetShellVarContext all
  CreateShortcut "$DESKTOP\${APPNAME}.lnk" "$INSTDIR\dover.exe" "" "$INSTDIR\dover.exe" 0 SW_SHOWNORMAL "" "${LNK_MARK}"
FunctionEnd

; Dover Legacy's shortcut is named "Dover" too, so the Start menu would list two. Legacy came
; through scoop, whose shortcut is Start menu\Programs\Scoop Apps\Dover.lnk (per user, or for
; all users after `scoop install -g`), pointing into scoop's own apps folder. One that is not this
; install's is renamed "Dover Legacy" before this install writes its own, so both stay; Legacy's
; program files are never touched. `scoop uninstall dover` deletes only Dover.lnk, so a renamed
; one stays behind after it. A shortcut whose target can't be read is not this install's either.
; Checked for all users and for the user running the installer, in Scoop Apps, at the top of the
; Start menu and on the desktop.
!macro LnkTarget UN
; $R1 is the shortcut at $R0's target and $R2 its description, each "" when it can't be read.
Function ${UN}LnkTarget
  Push $1
  Push $2
  Push $3
  StrCpy $R1 ""
  StrCpy $R2 ""
  ; CLSID_ShellLink, IID_IShellLinkW
  System::Call "ole32::CoCreateInstance(g '{00021401-0000-0000-C000-000000000046}', p 0, i 1, g '{000214F9-0000-0000-C000-000000000046}', *p .r1) i .r3"
  IntCmp $3 0 0 lnk_done lnk_done
  ; IShellLinkW::QueryInterface(IID_IPersistFile)
  System::Call "$1->0(g '{0000010b-0000-0000-C000-000000000046}', *p .r2) i .r3"
  IntCmp $3 0 0 lnk_release lnk_release
  ; IPersistFile::Load(path, STGM_READ)
  System::Call "$2->5(w R0, i 0) i .r3"
  IntCmp $3 0 0 lnk_persist lnk_persist
  ; IShellLinkW::GetPath(buf, size, NULL, 0): the target with its variables expanded
  System::Call "$1->3(w .R1, i ${NSIS_MAX_STRLEN}, p 0, i 0)"
  ; IShellLinkW::GetDescription(buf, size): this installer's mark, LNK_MARK
  System::Call "$1->6(w .R2, i ${NSIS_MAX_STRLEN})"
  lnk_persist:
  System::Call "$2->2()"
  lnk_release:
  System::Call "$1->2()"
  lnk_done:
  Pop $3
  Pop $2
  Pop $1
FunctionEnd
!macroend
!insertmacro LnkTarget ""
!insertmacro LnkTarget "un."

; Every shortcut this installer makes carries the app id as its description. A shortcut is this
; install's when it carries the mark or points at $INSTDIR\dover.exe: the path alone can read
; otherwise (this 32-bit installer may see %ProgramFiles% expanded to the x86 folder), and every
; 2.0 shortcut carries the mark from the first release. $R3 is "ours" or "".
!macro IsOurs UN
Function ${UN}IsOurs
  StrCpy $R3 ""
  StrCmp $R2 "${LNK_MARK}" ours
  StrCmp $R1 "$INSTDIR\dover.exe" ours
  Return
  ours:
  StrCpy $R3 "ours"
FunctionEnd
!macroend
!insertmacro IsOurs ""
!insertmacro IsOurs "un."

; Renames $0\Dover.lnk to "Dover Legacy.lnk" when it is not this install's. When a "Dover
; Legacy.lnk" is there already, Legacy keeps that one, and this install's shortcut takes the name.
Function KeepLegacyShortcut
  IfFileExists "$0\${APPNAME}.lnk" 0 keep_done
  StrCpy $R0 "$0\${APPNAME}.lnk"
  Call LnkTarget
  Call IsOurs
  StrCmp $R3 "ours" keep_done
  IfFileExists "$0\${APPNAME} Legacy.lnk" keep_done
  Rename "$0\${APPNAME}.lnk" "$0\${APPNAME} Legacy.lnk"
  keep_done:
FunctionEnd

Function KeepLegacyShortcuts
  System::Call "ole32::CoInitialize(p 0)"
  SetShellVarContext current
  StrCpy $0 "$SMPROGRAMS\Scoop Apps"
  Call KeepLegacyShortcut
  StrCpy $0 $SMPROGRAMS
  Call KeepLegacyShortcut
  StrCpy $0 $DESKTOP
  Call KeepLegacyShortcut
  SetShellVarContext all
  StrCpy $0 "$SMPROGRAMS\Scoop Apps"
  Call KeepLegacyShortcut
  StrCpy $0 $SMPROGRAMS
  Call KeepLegacyShortcut
  StrCpy $0 $DESKTOP
  Call KeepLegacyShortcut
  System::Call "ole32::CoUninitialize()"
FunctionEnd

; The uninstaller removes a "Dover" shortcut only when it is this install's: never Legacy's, and
; never the one renamed "Dover Legacy".
Function un.DropOwnShortcut
  IfFileExists "$0\${APPNAME}.lnk" 0 drop_done
  StrCpy $R0 "$0\${APPNAME}.lnk"
  Call un.LnkTarget
  Call un.IsOurs
  StrCmp $R3 "ours" 0 drop_done
  Delete "$0\${APPNAME}.lnk"
  drop_done:
FunctionEnd

Section "Install"
  Call CheckInstDir
  StrCmp $R0 "ok" +3
    MessageBox MB_ICONSTOP "${APPNAME} installs only in a folder inside $PROGRAMFILES64." /SD IDOK
    Abort
  SetShellVarContext all
  SetOutPath "$INSTDIR"
  File /r "${STAGE}\*"
  Call KeepLegacyShortcuts
  SetShellVarContext all
  CreateShortcut "$SMPROGRAMS\${APPNAME}.lnk" "$INSTDIR\dover.exe" "" "$INSTDIR\dover.exe" 0 SW_SHOWNORMAL "" "${LNK_MARK}"
  ; A pre-2.0 Dover 2 install in this folder: drop its keys so it isn't listed twice. Dover
  ; Legacy installs elsewhere and keeps its own keys.
  ReadRegStr $0 HKLM "Software\${APPNAME}" "InstallDir"
  StrCmp $0 "$INSTDIR" 0 +3
    DeleteRegKey HKLM "Software\${APPNAME}"
    DeleteRegKey HKLM "${OLD_UNINST}"
  ; Builds before this one wrote their keys in the 32-bit view.
  SetRegView 32
  ReadRegStr $0 HKLM "Software\${APPNAME}" "InstallDir"
  StrCmp $0 "$INSTDIR" 0 +3
    DeleteRegKey HKLM "Software\${APPNAME}"
    DeleteRegKey HKLM "${OLD_UNINST}"
  ReadRegStr $0 HKLM "Software\${APPID}" "InstallDir"
  StrCmp $0 "$INSTDIR" 0 +3
    DeleteRegKey HKLM "Software\${APPID}"
    DeleteRegKey HKLM "${UNINST}"
  SetRegView 64
  WriteRegStr HKLM "Software\${APPID}" "InstallDir" "$INSTDIR"
  WriteUninstaller "$INSTDIR\uninstall.exe"
  ; The entry in Settings > Apps.
  WriteRegStr HKLM "${UNINST}" "DisplayName" "${APPNAME}"
  WriteRegStr HKLM "${UNINST}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINST}" "DisplayIcon" "$INSTDIR\dover.exe"
  WriteRegStr HKLM "${UNINST}" "Publisher" "Qoinly"
  WriteRegStr HKLM "${UNINST}" "URLInfoAbout" "https://usedover.app"
  WriteRegStr HKLM "${UNINST}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINST}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegDWORD HKLM "${UNINST}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINST}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  WriteRegDWORD HKLM "${UNINST}" "EstimatedSize" $0
SectionEnd

Section "Uninstall"
  SetShellVarContext all
  Delete "$INSTDIR\dover.exe"
  ; The notices from scripts/notices.txt.
  Delete "$INSTDIR\LICENSE"
  Delete "$INSTDIR\THIRD_PARTY_NOTICES.md"
  RMDir /r "$INSTDIR\licenses"
  Delete "$INSTDIR\uninstall.exe"
  System::Call "ole32::CoInitialize(p 0)"
  StrCpy $0 $SMPROGRAMS
  Call un.DropOwnShortcut
  StrCpy $0 $DESKTOP
  Call un.DropOwnShortcut
  System::Call "ole32::CoUninitialize()"
  RMDir "$INSTDIR"
  DeleteRegKey HKLM "${UNINST}"
  DeleteRegKey HKLM "Software\${APPID}"
SectionEnd
