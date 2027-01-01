$dir = $env:RUNNER_TEMP
$exe = "$dir\fake.cmd"
[IO.File]::WriteAllText($exe, "@echo off`r`necho started`r`nstart /b ping -n 15 127.0.0.1`r`nexit /b 3`r`n")
$common = "$PWD\lib\common.ps1"
function Run($name, $body, $exit = 'exit 3') {
    $f = "$dir\w.ps1"; $log = "$dir\log.txt"; Remove-Item $log -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($f, ". '$common'`r`n`$sw=[Diagnostics.Stopwatch]::StartNew()`r`n$body`r`n[IO.File]::AppendAllText('$log', `"body done `$(`$sw.Elapsed) `$dbg`")`r`n$exit`r`n")
    $t = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start((New-Object Diagnostics.ProcessStartInfo -Property @{FileName='powershell'; Arguments="-NoProfile -ExecutionPolicy Bypass -File `"$f`""; UseShellExecute=$false; RedirectStandardOutput=$true; RedirectStandardError=$true}))
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit(40000) | Out-Null; $exited = $t.Elapsed
    $o.Wait(40000) | Out-Null; $oe = $t.Elapsed; $e.Wait(40000) | Out-Null; $ee = $t.Elapsed
    "== $name : process exit $exited, stdout eof $oe, stderr eof $ee, $(Get-Content $log -Raw -ErrorAction SilentlyContinue)"
}
$dbg = '$dbg = ""; try { $k=[VabNative.Handles]; $dbg = (-10,-11,-12 | % { "$($k::GetStdHandle($_))" }) -join "," } catch { $dbg = "$_" };'
Run 'A plain timed' "`$r = Invoke-VabTimed '$exe' @() 0"
Run 'B disable + timed' "Disable-VabHandleInheritance; $dbg `$r = Invoke-VabTimed '$exe' @() 0"
Run 'C disable + timed + hard exit' "Disable-VabHandleInheritance; `$r = Invoke-VabTimed '$exe' @() 0" '[Environment]::Exit(3)'
Run 'D disable + shellexecute' "Disable-VabHandleInheritance; `$p=[Diagnostics.Process]::Start((New-Object Diagnostics.ProcessStartInfo -Property @{FileName='$exe';WindowStyle='Hidden'})); `$p.WaitForExit()"
Run 'E shellexecute only' "`$p=[Diagnostics.Process]::Start((New-Object Diagnostics.ProcessStartInfo -Property @{FileName='$exe';WindowStyle='Hidden'})); `$p.WaitForExit()"
Run 'F nothing' "`$x=1"
