# Starts the scheduled task and waits for the file it creates last to appear
# in the directory. Watching starts before the task does, and its events
# queue up until taken, so that the file cannot appear unseen.
param(
  [Parameter(Mandatory)] [string] $Task,
  [Parameter(Mandatory)] [string] $Directory,
  [Parameter(Mandatory)] [string] $File
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$watcher = [System.IO.FileSystemWatcher]::new($Directory, $File)
$watcher.NotifyFilter = [System.IO.NotifyFilters]::FileName
$null = Register-ObjectEvent -InputObject $watcher -EventName Created
$null = Register-ObjectEvent -InputObject $watcher -EventName Renamed
$watcher.EnableRaisingEvents = $true
Start-ScheduledTask -TaskName $Task
while (-not (Test-Path -LiteralPath (Join-Path $Directory $File))) {
  Wait-Event | Remove-Event
}
$watcher.Dispose()
