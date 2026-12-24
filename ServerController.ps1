# ServerController.ps1
# Hands-free host panel: git pull -> claim lock -> tunnel -> server -> (stop) -> git push -> release lock
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$root     = $PSScriptRoot
$me       = $env:COMPUTERNAME
$lockFile = Join-Path $root "host.lock"
$mcrcon   = Join-Path $root "mcrcon.exe"
$playit   = "C:\Program Files\playit_gg\bin\playit.exe"
$logPath  = Join-Path $root "logs\latest.log"
$javaArgs = "-Xmx4G -Xms4G -jar server.jar nogui"

$script:phase       = "idle"   # idle | syncing | running | stopping
$script:server      = $null
$script:restarting  = $false
$script:pendingSync = $false
$script:startedPlayit = $false
$script:closeAt     = $null

# ---------- UI ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = "Minecraft Server Control Panel"
$form.BackColor = [System.Drawing.Color]::FromArgb(45, 45, 48)
$form.Size = New-Object System.Drawing.Size(650,480)
$form.StartPosition = "CenterScreen"

$textBox = New-Object System.Windows.Forms.TextBox
$textBox.Location = New-Object System.Drawing.Point(20,70)
$textBox.Size = New-Object System.Drawing.Size(590,350)
$textBox.MultiLine = $true
$textBox.ScrollBars = "Vertical"
$textBox.ReadOnly = $true
$textBox.BackColor = [System.Drawing.Color]::Black
$textBox.ForeColor = [System.Drawing.Color]::LimeGreen
$textBox.Font = New-Object System.Drawing.Font("Consolas", 9)
$form.Controls.Add($textBox)

function New-Button($text, $x, $color) {
    $b = New-Object System.Windows.Forms.Button
    $b.Location = New-Object System.Drawing.Point($x, 15)
    $b.Size = New-Object System.Drawing.Size(130, 40)
    $b.Text = $text
    $b.Font = New-Object System.Drawing.Font("Arial", 10, [System.Drawing.FontStyle]::Bold)
    $b.BackColor = $color
    $form.Controls.Add($b)
    return $b
}
# $btnStart   = New-Button "Start Server"   20  ([System.Drawing.Color]::LightGreen)
$btnStop    = New-Button "Stop Server"    165 ([System.Drawing.Color]::LightCoral)
$btnRestart = New-Button "Restart Server" 310 ([System.Drawing.Color]::LightSkyBlue)

# ---------- Helpers ----------
function Show-Msg([string]$t) {
    $textBox.Text = $t
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-Buttons {
    if ($script:pendingSync) { $btnStart.Text = "Retry Upload" } else { $btnStart.Text = "Start Server" }
    $btnStart.Enabled   = ($script:phase -eq "idle")
    $btnStop.Enabled    = ($script:phase -eq "running")
    $btnRestart.Enabled = ($script:phase -eq "running")
}

# Reads a value from server.properties (so the RCON password is not hardcoded here)
function Get-Prop([string]$name) {
    $file = Join-Path $root "server.properties"
    $line = Get-Content $file | Where-Object { $_ -match ("^\s*" + [regex]::Escape($name) + "\s*=") } | Select-Object -First 1
    if ($line) { return (($line -split "=", 2)[1].Trim() -replace '\\(.)', '$1') }
    return $null
}

# Runs git without a window and without freezing the UI
function Invoke-Git([string]$gitArgs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "git"
    $psi.Arguments = $gitArgs
    $psi.WorkingDirectory = $root
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables["GIT_TERMINAL_PROMPT"] = "0"
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    while (-not $p.HasExited) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 100
    }
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Out = ($outTask.Result + $errTask.Result) }
}

function Send-Rcon([string]$command) {
    if (-not (Test-Path $mcrcon)) { return $false }
    $pw   = Get-Prop "rcon.password"
    $port = Get-Prop "rcon.port"
    $p = Start-Process $mcrcon -ArgumentList "-H 127.0.0.1 -P $port -p `"$pw`" $command" -WorkingDirectory $root -WindowStyle Hidden -PassThru -Wait
    return ($p.ExitCode -eq 0)
}

function Start-JavaServer {
    $script:server = Start-Process "java" -ArgumentList $javaArgs -WorkingDirectory $root -WindowStyle Hidden -PassThru
}

# ---------- Main flow ----------
function Start-Hosting {
    if ($script:phase -ne "idle") { return }
    if ($script:pendingSync) { Complete-Hosting; return }

    $script:phase = "syncing"; Set-Buttons
    try {
        Show-Msg "Checking GitHub for the latest world..."

        # Recover from a crash: save leftover changes locally before pulling
        $st = Invoke-Git "status --porcelain"
        if ($st.Out.Trim()) {
            Show-Msg "Found unsaved changes from a previous session. Saving them first..."
            Invoke-Git "add -A" | Out-Null
            Invoke-Git "commit -m `"Recovered changes ($me)`"" | Out-Null
        }

        $r = Invoke-Git "pull --ff-only"
        if ($r.Code -ne 0) { throw "Could not get the latest world.`r`n`r`n$($r.Out)" }

        # Someone else hosting? (a lock with our own name is a leftover from our own crash)
        if (Test-Path $lockFile) {
            $holder = (Get-Content $lockFile -Raw).Trim()
            if ($holder -ne $me) {
                throw "$holder is hosting right now, or has not finished uploading.`r`nTry again once they are done."
            }
        }

        Show-Msg "Claiming the host lock..."
        Set-Content -Path $lockFile -Value $me -Encoding ASCII
        Invoke-Git "add host.lock" | Out-Null
        $c = Invoke-Git "commit -m `"Lock: $me is hosting`""
        $p = Invoke-Git "push"
        if ($p.Code -ne 0) {
            if ($c.Code -eq 0) { Invoke-Git "reset --mixed HEAD~1" | Out-Null }
            Remove-Item $lockFile -ErrorAction SilentlyContinue
            throw "Could not upload the lock (offline?).`r`n`r`n$($p.Out)"
        }

        Show-Msg "Starting tunnel and server..."
        if ((Test-Path $playit) -and -not (Get-Process -Name "playit" -ErrorAction SilentlyContinue)) {
            Start-Process $playit -WindowStyle Minimized
            $script:startedPlayit = $true
        }
        Start-JavaServer
        $script:phase = "running"
    }
    catch {
        $script:phase = "idle"
        Show-Msg ("COULD NOT START`r`n`r`n" + $_.Exception.Message)
    }
    Set-Buttons
}

function Complete-Hosting {
    $script:phase = "syncing"; Set-Buttons
    Show-Msg "Server stopped. Uploading the world to GitHub - do not turn off the PC..."

    Remove-Item $lockFile -ErrorAction SilentlyContinue
    Invoke-Git "add -A" | Out-Null
    Invoke-Git "commit -m `"Session $(Get-Date -Format 'yyyy-MM-dd HH:mm') ($me)`"" | Out-Null
    $p = Invoke-Git "push"

    if ($p.Code -eq 0) {
        $script:pendingSync = $false
        if ($script:startedPlayit) {
            Stop-Process -Name "playit" -ErrorAction SilentlyContinue
            $script:startedPlayit = $false
        }
        Show-Msg "DONE. The world is uploaded and the lock is released.`r`nYour friend can start now.`r`n`r`nThis window closes in 10 seconds."
        $script:closeAt = (Get-Date).AddSeconds(10)
    } else {
        $script:pendingSync = $true
        Show-Msg "UPLOAD FAILED (offline?). Your world is safe on this PC.`r`nPress 'Retry Upload' when you are back online.`r`n`r`n$($p.Out)"
    }
    $script:phase = "idle"; Set-Buttons
}

# ---------- Buttons ----------
$btnStart.Add_Click({ Start-Hosting })

$btnStop.Add_Click({
    if ($script:phase -ne "running") { return }
    if (Send-Rcon "stop") {
        $script:phase = "stopping"; Set-Buttons
    } else {
        [System.Windows.Forms.MessageBox]::Show("Could not reach the server. If it is still starting up, wait a minute and try again.", "Notice") | Out-Null
    }
})

$btnRestart.Add_Click({
    if ($script:phase -ne "running") { return }
    if (Send-Rcon "stop") {
        $script:restarting = $true
        $script:phase = "stopping"; Set-Buttons
    } else {
        [System.Windows.Forms.MessageBox]::Show("Could not reach the server. If it is still starting up, wait a minute and try again.", "Notice") | Out-Null
    }
})

# ---------- Timer: log view + detect server exit ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick({
    if ($script:closeAt -and (Get-Date) -gt $script:closeAt) {
        $script:closeAt = $null
        $form.Close()
        return
    }
    if ($script:phase -eq "running" -or $script:phase -eq "stopping") {
        if (Test-Path $logPath) {
            $lines = Get-Content $logPath -Tail 22 -ErrorAction SilentlyContinue
            $textBox.Text = [string]::Join("`r`n", $lines)
            $textBox.SelectionStart = $textBox.Text.Length
            $textBox.ScrollToCaret()
        }
        if ($script:server -and $script:server.HasExited) {
            if ($script:restarting) {
                $script:restarting = $false
                Start-JavaServer
                $script:phase = "running"; Set-Buttons
            } else {
                Complete-Hosting
            }
        }
    }
})
$timer.Start()

# ---------- Safety: don't allow closing mid-session ----------
$form.Add_FormClosing({
    param($src, $e)
    if ($script:phase -ne "idle") {
        $e.Cancel = $true
        [System.Windows.Forms.MessageBox]::Show("The server is still running or saving. Press Stop Server and wait for DONE before closing.", "Please wait") | Out-Null
    } elseif ($script:pendingSync) {
        $ans = [System.Windows.Forms.MessageBox]::Show("The world has NOT been uploaded yet. Your friend will not get your progress. Close anyway?", "Warning", "YesNo")
        if ($ans -ne "Yes") { $e.Cancel = $true }
    }
})

# ---------- Go ----------
Set-Buttons
$form.Add_Shown({ Start-Hosting })
$form.ShowDialog() | Out-Null