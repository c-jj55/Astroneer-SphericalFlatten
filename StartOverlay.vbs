Set WshShell = CreateObject("WScript.Shell")
Set FSO = CreateObject("Scripting.FileSystemObject")
BaseDir = FSO.GetParentFolderName(WScript.ScriptFullName)
OverlayScript = BaseDir & "\ue4ss\Mods\SphericalFlatten\overlay.ps1"
If Not FSO.FileExists(OverlayScript) Then
    MsgBox "Overlay script not found:" & vbCrLf & OverlayScript, 48, "Astroneer SphericalFlatten"
    WScript.Quit 1
End If
Cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & OverlayScript & """"
WshShell.Run Cmd, 0, False
