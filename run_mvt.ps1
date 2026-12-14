# AGENT NOTE: run this file itself with pwsh, and it will spawn $Script (mvt.ps1)
# with pwsh too. Do not swap either pwsh.exe for powershell.exe - a powershell.exe
# child spawned this way (redirected stdio, no profile) fails to autoload
# Get-AuthenticodeSignature, which makes mvt.ps1 report "still unsigned" forever.
#   pwsh -NoProfile -File run_mvt.ps1 -Exe <path-to-exe> -Log <path-to-logfile> -Script <path-to-mvt.ps1>
# Launch one at a time. Parallel runs raced on the tf checkin of 24. Executables: it said "not modified", undid the edit and left the old exe
# there while dev1/dev3 got the new one, and mvt still exited 0. Runs now queue on a machine-wide lock, and Assert-MvtDeployed.ps1 proves the result.
param(
    [Parameter(Mandatory)][string]$Exe,
    [Parameter(Mandatory)][string]$Log,
    [Parameter(Mandatory)][string]$Script,
    [int]$MaxMinutes = 40
)
$pwshExe = Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path $pwshExe)) {
    $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { throw "pwsh.exe not found (checked `$PSHOME and PATH)." }
    $pwshExe = $cmd.Source
}
if (-not (Test-Path $Script)) { throw "Script not found: $Script" }
if (-not (Test-Path $Exe)) { throw "Exe not found: $Exe" }
# Hands off a ticket that is with the BA or in Code Request: no mvt run, no deploy, no check-in for it.
$twScript = 'C:\Users\AHussain\.agents\skills\mpts\scripts\Assert-TicketWorkable.ps1'
if (Test-Path -LiteralPath $twScript) {
    $twOut = (& $pwshExe -NoProfile -File $twScript -Path $Exe -Action 'mvt run' 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -eq 1) { throw "run_mvt refused: $twOut" }
}

$logDir = Split-Path $Log -Parent
if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

# Machine-wide lock: a second run waits here until the first has finished (and been verified).
$lockFile = Join-Path $env:TEMP 'mpts-run-mvt.lock'
$lock = $null
$lockDeadline = [DateTime]::UtcNow.AddMinutes($MaxMinutes * 4)
while (-not $lock) {
    try { $lock = [IO.File]::Open($lockFile, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch {
        if ([DateTime]::UtcNow -gt $lockDeadline) { throw "run_mvt lock $lockFile not free after $($MaxMinutes * 4) minutes." }
        Start-Sleep -Seconds 5
    }
}
$startedAt = Get-Date
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = $pwshExe
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Script`" `"$Exe`""
$psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$p = [Diagnostics.Process]::Start($psi)
$p.StandardInput.Close()
$out = $p.StandardOutput; $buf = New-Object char[] 4096
$task = $out.ReadAsync($buf, 0, 4096)
$deadline = [DateTime]::UtcNow.AddMinutes($MaxMinutes)
"START $Exe $(Get-Date)" | Set-Content $Log
while (-not $p.HasExited -and [DateTime]::UtcNow -lt $deadline) {
  if ($task.Wait(1000)) {
    $n = $task.Result
    if ($n -le 0) { break }
    Add-Content $Log (New-Object string($buf, 0, $n)) -NoNewline
    $task = $out.ReadAsync($buf, 0, 4096)
  }
}
if (-not $p.HasExited) { Add-Content $Log "`nTIMEOUT - stopping mvt"; Stop-Process -Id $p.Id -Force }
$p.WaitForExit(); Add-Content $Log "`nEXIT $($p.ExitCode) $(Get-Date)"
# Prove the result: copies identical, signed, version right, a real changeset today after this run began.
$screen = [IO.Path]::GetFileNameWithoutExtension($Exe)
$assert = 'C:\Users\AHussain\.agents\skills\mpts\scripts\Assert-MvtDeployed.ps1'
$finalCode = $p.ExitCode
if (Test-Path -LiteralPath $assert) {
    $res = @(& $pwshExe -NoProfile -ExecutionPolicy Bypass -File $assert -Screen $screen -Since $startedAt 2>&1 | ForEach-Object { "$_" })
    $assertCode = $LASTEXITCODE
    Add-Content $Log ("`n" + ($res -join "`n"))
    Add-Content $Log "ASSERT-MVT-DEPLOYED EXIT $assertCode"
    if ($assertCode -ne 0 -and $finalCode -eq 0) { $finalCode = 3 }
}
else { Add-Content $Log "`nAssert-MvtDeployed.ps1 not found at $assert - result not proven"; if ($finalCode -eq 0) { $finalCode = 3 } }
$lock.Dispose()
exit $finalCode
