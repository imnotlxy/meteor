# The hold command of tool/e2e/windows/launcher.dart: makes a run of
# tool/e2e/windows.sh the only one with the user it logs in as, whose console
# its scenarios use, from before it copies the checkout until it cleaned up.
# The file stays open without sharing as long as this runs, and Windows closes
# it as the process ends, however it ends, so no run is ever locked out by one
# that is gone. It runs until its input ends.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$path = Join-Path $env:LOCALAPPDATA 'MeteorE2E.lock'
try {
  $lock = [System.IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None')
} catch [System.IO.IOException] {
  $ERROR_SHARING_VIOLATION = 32
  if (($_.Exception.HResult -band 0xFFFF) -ne $ERROR_SHARING_VIOLATION) { throw }
  # EX_TEMPFAIL, which tool/e2e/windows.sh tells apart.
  exit 75
}
[Console]::Out.WriteLine('ready')
[Console]::Out.Flush()
$null = [Console]::In.ReadToEnd()
$lock.Dispose()
