' Hidden launcher for the jarvis-pc-power service (no console window).
Option Explicit
Dim fso, shell, dir, node
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
shell.CurrentDirectory = dir
node = "node.exe"
On Error Resume Next
If fso.FileExists("C:\Program Files\nodejs\node.exe") Then
  node = """C:\Program Files\nodejs\node.exe"""
End If
If Err.Number <> 0 Then Err.Clear
On Error GoTo 0
shell.Run node & " """ & dir & "\server.js""", 0, False
