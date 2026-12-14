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
    [int]$MaxMinutes = 40,
    # Where the other copies live (tests point these at scratch folders)
    [string]$ExecRoot = 'C:\TFS\MPTS2015\MPTS 2015 Development\24. Executables',
    [string]$Dev1Bin = '\\dev1\MPTS\Prod\BIN2015',
    [string]$Dev3Bin = '\\dev3\MPTS\Prod\BIN2015',
    [string]$SigningRoot = '\\VICTL105\Signing\MPTS 2015 Development\24. Executables',
    [switch]$NoTfsRename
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

# Casing: the exe name must equal its AssemblyName character for character, on every copy mvt touches. A case-only difference is renamed here, out loud
# (console and log, one line per copy); anything more than casing stops the run, and nothing is ever renamed quietly.
function Get-DiskName([string]$p) { (Get-ChildItem -LiteralPath (Split-Path $p -Parent) -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq (Split-Path $p -Leaf) } | Select-Object -First 1).Name }
function Rename-CaseOnly([string]$p, [string]$newName) {
    $dir = Split-Path $p -Parent; $tmp = "$newName.casing-$PID.tmp"
    Rename-Item -LiteralPath $p -NewName $tmp -ErrorAction Stop
    try { Rename-Item -LiteralPath (Join-Path $dir $tmp) -NewName $newName -ErrorAction Stop }
    catch { Rename-Item -LiteralPath (Join-Path $dir $tmp) -NewName (Split-Path $p -Leaf) -ErrorAction SilentlyContinue; throw }
}
$casingLines = New-Object System.Collections.Generic.List[string]
$asmName = $null; try { $asmName = [Reflection.AssemblyName]::GetAssemblyName($Exe).Name } catch { }
if ($asmName) {
    $wantFile = "$asmName.exe"
    $exeDisk = Get-DiskName $Exe
    if ($exeDisk -and [IO.Path]::GetFileNameWithoutExtension($exeDisk) -cne $asmName -and [IO.Path]::GetFileNameWithoutExtension($exeDisk) -ine $asmName) {
        throw "run_mvt refused: $Exe is named '$exeDisk' but its AssemblyName is '$asmName'. More than casing differs, so nothing was renamed."
    }
    $dept = $asmName.Substring(0, [Math]::Min(2, $asmName.Length)).ToUpper()
    $copies = [ordered]@{
        'build output'   = $Exe
        '24. Executables' = $(if (Test-Path -LiteralPath (Join-Path (Join-Path $ExecRoot $dept) $wantFile)) { Join-Path (Join-Path $ExecRoot $dept) $wantFile } else { Join-Path (Join-Path $ExecRoot 'ReportWrappers') $wantFile })
        'dev1'           = Join-Path $Dev1Bin $wantFile
        'dev3'           = Join-Path $Dev3Bin $wantFile
        'signing share'  = Join-Path (Join-Path $SigningRoot $dept) $wantFile
    }
    foreach ($k in $copies.Keys) {
        $p = $copies[$k]
        $have = $null; try { $have = Get-DiskName $p } catch { }
        if (-not $have -or $have -ceq $wantFile) { continue }
        $newPath = Join-Path (Split-Path $p -Parent) $wantFile
        if ($k -eq '24. Executables') {
            # A tracked file: tf rename makes a pending rename; it is never done over another pending change
            $tf = 'C:\Program Files\Microsoft Visual Studio\18\Professional\Common7\IDE\CommonExtensions\Microsoft\TeamFoundation\Team Explorer\TF.exe'
            if ($NoTfsRename -or -not (Test-Path -LiteralPath $tf)) { $casingLines.Add("CASING NOT CHANGED [$k] ${have}: needs 'tf rename' to $wantFile (skipped$(if ($NoTfsRename) { ', -NoTfsRename' } else { ', tf.exe not found' }))"); continue }
            $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $st = (& $tf status (Join-Path (Split-Path $p -Parent) $have) /format:detailed /noprompt 2>&1 | Out-String)
            if ($st -match '(?m)^\s*Change\s*:') { $ErrorActionPreference = $eap; $casingLines.Add("CASING NOT CHANGED [$k] ${have}: it has another pending change, rename it after that is checked in"); continue }
            $o = (& $tf rename (Join-Path (Split-Path $p -Parent) $have) $newPath /noprompt 2>&1 | Out-String); $rc = $LASTEXITCODE
            $ErrorActionPreference = $eap
            if ($rc -ne 0) { $casingLines.Add("CASING FAILED [$k] ${have} -> ${wantFile}: tf rename said: $($o.Trim())"); continue }
            $casingLines.Add("CASING RENAME [$k] $have -> $wantFile (tf rename: pending rename, the check-in carries it)")
        }
        else {
            try { Rename-CaseOnly $p $wantFile; $casingLines.Add("CASING RENAME [$k] $have -> $wantFile") }
            catch { $casingLines.Add("CASING FAILED [$k] ${have} -> ${wantFile}: $($_.Exception.Message)") }
        }
    }
    $exeNow = Join-Path (Split-Path $Exe -Parent) $wantFile
    if ((Test-Path -LiteralPath $exeNow) -and $exeNow -cne $Exe) { $Exe = $exeNow }
    foreach ($l in $casingLines) { Write-Host $l -ForegroundColor Yellow }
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
foreach ($l in $casingLines) { Add-Content $Log $l }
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
