#!/usr/bin/env python3
"""Display one local alert. No credentials, networking or shell expansion."""
import html
import os
import subprocess
import sys

MAC = """on run argv
if item 3 of argv is "sound" then
    display notification (item 2 of argv) with title (item 1 of argv) sound name "Glass"
else
    display notification (item 2 of argv) with title (item 1 of argv)
end if
end run"""

# Windows PowerShell owns the app identity. Text is assigned through the
# XML DOM and never interpolated into the command or parsed as markup.
WINDOWS = r"""
$ErrorActionPreference = 'Stop'
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] > $null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] > $null
$doc = New-Object Windows.Data.Xml.Dom.XmlDocument
$doc.LoadXml('<toast><visual><binding template="ToastGeneric"><text/><text/></binding></visual><audio/></toast>')
$lines = $doc.GetElementsByTagName('text')
$lines.Item(0).InnerText = $env:LERA_ALERT_TITLE
$lines.Item(1).InnerText = $env:LERA_ALERT_TEXT
if ($env:LERA_ALERT_AUDIO -eq 'silent') {
    $doc.GetElementsByTagName('audio').Item(0).SetAttribute('silent', 'true')
}
$app = "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe"
$toast = [Windows.UI.Notifications.ToastNotification]::new($doc)
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show($toast)
"""


def deliver(channel, body, audio):
    title = "Lera · " + channel.upper()
    if sys.platform == "win32":
        shell = os.path.join(os.environ["SystemRoot"], "System32",
                             "WindowsPowerShell", "v1.0", "powershell.exe")
        subprocess.run([shell, "-NoProfile", "-NonInteractive", "-Command", WINDOWS],
                       env=dict(os.environ, LERA_ALERT_TITLE=title, LERA_ALERT_TEXT=body,
                                LERA_ALERT_AUDIO=audio), check=True)
    elif sys.platform == "darwin":
        subprocess.run(["/usr/bin/osascript", "-", title, body, audio],
                       input=MAC, text=True, check=True)
    elif sys.platform.startswith("linux"):
        hint = ("string:sound-name:message-new-instant" if audio == "sound"
                else "boolean:suppress-sound:true")
        subprocess.run(["notify-send", "--app-name=Lera", "--hint=" + hint,
                        "--", title, html.escape(body, quote=False)], check=True)
    else:
        raise SystemExit("Unsupported desktop")


def main():
    if len(sys.argv) != 4 or sys.argv[3] not in ("sound", "silent"):
        raise SystemExit("Expected channel, text and sound or silent")
    deliver(*sys.argv[1:])


if __name__ == "__main__":
    main()
