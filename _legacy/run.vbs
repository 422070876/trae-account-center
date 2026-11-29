' Trae CN 账号中心 —— 无窗口启动
' 双击本文件即可，不会出现控制台黑框（wscript 根本不分配控制台）
Option Explicit

Dim fso, sh, base, script
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")

base = fso.GetParentFolderName(WScript.ScriptFullName)
script = base & "\app.py"

If Not fso.FileExists(script) Then
  MsgBox "找不到 app.py，请确认本文件与 app.py 在同一目录。", 16, "Trae 账号中心"
  WScript.Quit 1
End If

sh.CurrentDirectory = base

' 优先用 pythonw（无窗口），没有就退回 python
On Error Resume Next
sh.Run "pythonw.exe """ & script & """", 0, False
If Err.Number <> 0 Then
  Err.Clear
  sh.Run "python.exe """ & script & """", 0, False
  If Err.Number <> 0 Then
    MsgBox "启动失败：找不到 python / pythonw，请确认已安装 Python 3.11+ 并在 PATH 中。", 16, "Trae 账号中心"
  End If
End If
