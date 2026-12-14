<#
.SYNOPSIS
    PSSM 0.2 - PowerShell Startup Manager.

.DESCRIPTION
    Lists, disables, re-enables and removes programs that start with Windows:
      - Registry Run / RunOnce keys (current user, all users, 32-bit apps)
      - Startup folders (current user, all users)
      - Scheduled tasks with a logon or boot trigger

    Disabling uses the same mechanism as Task Manager and Settings > Apps > Startup
    (the Explorer\StartupApproved registry keys), so items disabled here show as
    disabled there too, and vice versa. Scheduled tasks are disabled as tasks.

    Before anything is removed, a backup is written to %LOCALAPPDATA%\PSSM\Backups
    (.reg file for registry entries, a copy of the file for startup-folder items,
    exported XML for scheduled tasks).

    Machine-wide items (HKLM, the All Users startup folder, most tasks) can only
    be changed when PowerShell is running as Administrator.

.NOTES
    Run it with:
        irm https://raw.githubusercontent.com/vallenrod/PSSM/main/PSSM.ps1 | iex
    or download it and run .\PSSM.ps1

    Everything runs inside a script block so nothing leaks into the calling session
    when the script is started through Invoke-Expression.
#>

& {
    $PssmVersion = '0.2'

    if ($PSVersionTable.PSVersion.Major -lt 5) {
        Write-Host "PSSM needs PowerShell 5.1 or newer (this is $($PSVersionTable.PSVersion))." -ForegroundColor Red
        return
    }
    if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
        Write-Host 'PSSM only works on Windows.' -ForegroundColor Red
        return
    }

    $IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
        IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    $LegacyPrefix = '_DISABLED_'
    $Approved     = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'

    # Registry locations Windows runs at logon. 'Approved' is the StartupApproved key that
    # holds the enabled/disabled flag for that location; RunOnce keys have none.
    $RunKeys = @(
        @{ Label = 'Registry Run (User)';            Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run';                 Approved = "HKCU:\$Approved\Run";   Machine = $false }
        @{ Label = 'Registry RunOnce (User)';        Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce';             Approved = $null;                   Machine = $false }
        @{ Label = 'Registry Run (Machine)';         Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run';                 Approved = "HKLM:\$Approved\Run";   Machine = $true }
        @{ Label = 'Registry RunOnce (Machine)';     Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce';             Approved = $null;                   Machine = $true }
        @{ Label = 'Registry Run (Machine 32-bit)';  Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run';     Approved = "HKLM:\$Approved\Run32"; Machine = $true }
        @{ Label = 'Registry RunOnce (Mach. 32-bit)'; Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce'; Approved = $null;                  Machine = $true }
    )

    $StartupFolders = @(
        @{ Label = 'Startup Folder (User)';      Path = [Environment]::GetFolderPath('Startup');       Approved = "HKCU:\$Approved\StartupFolder"; Machine = $false }
        @{ Label = 'Startup Folder (All Users)'; Path = [Environment]::GetFolderPath('CommonStartup'); Approved = "HKLM:\$Approved\StartupFolder"; Machine = $true }
    )

    # ------------------------------------------------------------------
    # Registry helpers. These use .NET directly so value names containing
    # wildcard characters are handled literally, and so a 32-bit PowerShell
    # on 64-bit Windows still sees the real (64-bit) registry.
    # ------------------------------------------------------------------
    function Open-RegistryKey {
        param([string]$Path, [switch]$Writable, [switch]$Create)
        $hiveName, $subKey = $Path -split ':\\', 2
        $hive = switch ($hiveName) {
            'HKCU' { [Microsoft.Win32.RegistryHive]::CurrentUser }
            'HKLM' { [Microsoft.Win32.RegistryHive]::LocalMachine }
            default { throw "Unsupported registry hive: $hiveName" }
        }
        $view = if ([Environment]::Is64BitOperatingSystem) { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Default }
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hive, $view)
        try {
            if ($Create) { return $base.CreateSubKey($subKey) }
            return $base.OpenSubKey($subKey, [bool]$Writable)
        } finally {
            $base.Dispose()
        }
    }

    function Get-ApprovedState {
        # Returns $true (enabled) unless the StartupApproved value marks the item disabled.
        param([string]$ApprovedPath, [string]$Name)
        if (-not $ApprovedPath) { return $true }
        $key = Open-RegistryKey $ApprovedPath
        if (-not $key) { return $true }
        try {
            $bytes = $key.GetValue($Name)
            if ($bytes -is [byte[]] -and $bytes.Length -gt 0) {
                # 0x02 / 0x06 = enabled, 0x03 / 0x07 = disabled (low bit set)
                return (($bytes[0] -band 1) -eq 0)
            }
            return $true
        } finally {
            $key.Dispose()
        }
    }

    function Set-ApprovedState {
        # Writes the 12-byte value Task Manager uses: a 4-byte flag followed by
        # an 8-byte FILETIME recording when the item was disabled.
        param([string]$ApprovedPath, [string]$Name, [bool]$Enabled)
        $bytes = New-Object byte[] 12
        if ($Enabled) {
            $bytes[0] = 0x02
        } else {
            $bytes[0] = 0x03
            [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc()).CopyTo($bytes, 4)
        }
        $key = Open-RegistryKey $ApprovedPath -Create
        try {
            $key.SetValue($Name, $bytes, [Microsoft.Win32.RegistryValueKind]::Binary)
        } finally {
            $key.Dispose()
        }
    }

    function Remove-ApprovedState {
        # Best effort: drop the leftover enabled/disabled flag of a removed item.
        param([string]$ApprovedPath, [string]$Name)
        if (-not $ApprovedPath) { return }
        try {
            $key = Open-RegistryKey $ApprovedPath -Writable
            if ($key) {
                try { $key.DeleteValue($Name, $false) } finally { $key.Dispose() }
            }
        } catch { }
    }

    # ------------------------------------------------------------------
    # Collecting startup items
    # ------------------------------------------------------------------
    function New-StartupItem {
        param(
            [string]$Kind, [string]$Type, [string]$Name, [string]$Command,
            [bool]$Enabled = $true, [bool]$CanDisable = $true, [bool]$NeedsAdmin = $false,
            [string]$KeyPath, $ValueKind, [string]$FilePath, [string]$ApprovedPath, $Task,
            [string]$Note
        )
        [pscustomobject]@{
            Kind         = $Kind          # Registry | File | Task
            Type         = $Type
            Name         = $Name
            Enabled      = $Enabled
            Command      = $Command
            CanDisable   = $CanDisable
            NeedsAdmin   = $NeedsAdmin
            KeyPath      = $KeyPath
            ValueKind    = $ValueKind
            FilePath     = $FilePath
            ApprovedPath = $ApprovedPath
            Task         = $Task
            Note         = $Note
        }
    }

    function Get-ShortcutTarget {
        param([string]$Path)
        if ($Path -notlike '*.lnk') { return $Path }
        try {
            $shell = New-Object -ComObject WScript.Shell
            $link  = $shell.CreateShortcut($Path)
            $target = ("$($link.TargetPath) $($link.Arguments)").Trim()
            if ($target) { return "$target   (via $([IO.Path]::GetFileName($Path)))" }
        } catch { }
        return $Path
    }

    function Get-StartupItem {
        $items = New-Object System.Collections.Generic.List[object]

        foreach ($src in $RunKeys) {
            $key = Open-RegistryKey $src.Path
            if (-not $key) { continue }
            try {
                foreach ($name in $key.GetValueNames()) {
                    if ([string]::IsNullOrEmpty($name)) { continue }   # skip the (Default) value
                    $note = $null
                    if ($name -like "$LegacyPrefix*") {
                        $note = 'Renamed by PSSM 0.1, which did NOT stop it from running. Use "Repair" in the menu.'
                    } elseif (-not $src.Approved) {
                        $note = 'RunOnce entry: runs once at next logon; cannot be disabled, only removed.'
                    }
                    $items.Add((New-StartupItem -Kind Registry -Type $src.Label -Name $name `
                        -Command ([string]$key.GetValue($name, $null, 'DoNotExpandEnvironmentNames')) `
                        -ValueKind $key.GetValueKind($name) `
                        -Enabled (Get-ApprovedState $src.Approved $name) `
                        -CanDisable ([bool]$src.Approved) -NeedsAdmin $src.Machine `
                        -KeyPath $src.Path -ApprovedPath $src.Approved -Note $note))
                }
            } finally {
                $key.Dispose()
            }
        }

        foreach ($src in $StartupFolders) {
            if (-not $src.Path -or -not (Test-Path -LiteralPath $src.Path)) { continue }
            Get-ChildItem -LiteralPath $src.Path -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'desktop.ini' } |
                ForEach-Object {
                    $items.Add((New-StartupItem -Kind File -Type $src.Label -Name $_.Name `
                        -Command (Get-ShortcutTarget $_.FullName) `
                        -Enabled (Get-ApprovedState $src.Approved $_.Name) `
                        -NeedsAdmin $src.Machine -FilePath $_.FullName -ApprovedPath $src.Approved))
                }
        }

        $tasks = @()
        try {
            $tasks = @(Get-ScheduledTask -ErrorAction Stop)
        } catch {
            Write-Host "Could not read scheduled tasks: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        foreach ($task in $tasks) {
            $triggerKinds = @($task.Triggers | Where-Object { $_ } | ForEach-Object {
                switch ($_.CimClass.CimClassName) {
                    'MSFT_TaskLogonTrigger' { 'Logon' }
                    'MSFT_TaskBootTrigger'  { 'Boot' }
                }
            } | Select-Object -Unique)
            if ($triggerKinds.Count -eq 0) { continue }

            $command = (@($task.Actions | Where-Object { $_ } | ForEach-Object {
                if ($_.CimClass.CimClassName -eq 'MSFT_TaskExecAction') {
                    ("$($_.Execute) $($_.Arguments)").Trim()
                } else {
                    "COM handler $($_.ClassId)"
                }
            }) -join '; ')

            $note = if ($task.TaskPath -like '\Microsoft\*') { 'Windows system task: change only if you know what it does.' } else { $null }
            $items.Add((New-StartupItem -Kind Task -Type "Scheduled Task ($($triggerKinds -join '/'))" `
                -Name "$($task.TaskPath)$($task.TaskName)" -Command $command `
                -Enabled ($task.State -ne 'Disabled') -Task $task -Note $note))
        }

        return $items.ToArray()
    }

    # ------------------------------------------------------------------
    # Display and selection
    # ------------------------------------------------------------------
    function Show-StartupItem {
        param([object[]]$Items)
        $i = 0
        foreach ($item in $Items) {
            $i++
            $state = if ($item.Enabled) { 'Enabled ' } else { 'Disabled' }
            $color = if ($item.Enabled) { 'Green' } else { 'DarkGray' }
            Write-Host ('[{0,3}] ' -f $i) -NoNewline
            Write-Host $state -ForegroundColor $color -NoNewline
            Write-Host (' | {0,-31} | {1}' -f $item.Type, $item.Name)
            Write-Host "        $($item.Command)" -ForegroundColor DarkGray
            if ($item.Note) { Write-Host "        ! $($item.Note)" -ForegroundColor Yellow }
        }
        Write-Host "`nTotal: $($Items.Count)"
    }

    function Select-StartupItem {
        param([object[]]$Items, [string]$Prompt)
        if ($Items.Count -eq 0) {
            Write-Host 'No matching startup items.'
            return
        }
        Write-Host ''
        Show-StartupItem $Items
        $answer = Read-Host "`n$Prompt (number, or Enter to cancel)"
        $number = 0
        if (-not [int]::TryParse($answer, [ref]$number)) { Write-Host 'Cancelled.'; return }
        if ($number -lt 1 -or $number -gt $Items.Count) { Write-Host 'Invalid number.' -ForegroundColor Yellow; return }
        return $Items[$number - 1]
    }

    function Confirm-Action {
        param([string]$Question)
        (Read-Host "$Question [y/N]") -match '^(y|yes)$'
    }

    function Test-CanModify {
        param($Item)
        if ($Item.NeedsAdmin -and -not $IsAdmin) {
            Write-Host "'$($Item.Name)' is a machine-wide item. Run PowerShell as Administrator to change it." -ForegroundColor Yellow
            return $false
        }
        return $true
    }

    # ------------------------------------------------------------------
    # Actions
    # ------------------------------------------------------------------
    function Set-StartupItemState {
        param($Item, [bool]$Enabled)
        if (-not (Test-CanModify $Item)) { return }
        if (-not $Item.CanDisable) {
            Write-Host "'$($Item.Name)' cannot be disabled, only removed." -ForegroundColor Yellow
            return
        }
        $verb = if ($Enabled) { 'enable' } else { 'disable' }
        try {
            if ($Item.Kind -eq 'Task') {
                if ($Enabled) { $Item.Task | Enable-ScheduledTask -ErrorAction Stop | Out-Null }
                else          { $Item.Task | Disable-ScheduledTask -ErrorAction Stop | Out-Null }
            } else {
                Set-ApprovedState -ApprovedPath $Item.ApprovedPath -Name $Item.Name -Enabled $Enabled
            }
            Write-Host "Done: $($verb)d '$($Item.Name)'." -ForegroundColor Green
        } catch {
            Write-Host "Could not $verb '$($Item.Name)': $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    function ConvertTo-RegFile {
        # Single-value .reg file; double-click it to restore the entry.
        param($Item)
        $regKey = $Item.KeyPath -replace '^HKCU:', 'HKEY_CURRENT_USER' -replace '^HKLM:', 'HKEY_LOCAL_MACHINE'
        $name   = $Item.Name.Replace('\', '\\').Replace('"', '\"')
        $data = switch ($Item.ValueKind.ToString()) {
            'String'       { '"' + $Item.Command.Replace('\', '\\').Replace('"', '\"') + '"' }
            'ExpandString' { 'hex(2):' + ((([Text.Encoding]::Unicode.GetBytes($Item.Command + [char]0)) | ForEach-Object { $_.ToString('x2') }) -join ',') }
            default        { $null }
        }
        if (-not $data) { return $null }
        "Windows Registry Editor Version 5.00`r`n`r`n[$regKey]`r`n`"$name`"=$data`r`n"
    }

    function Backup-StartupItem {
        param($Item)
        $dir = Join-Path $env:LOCALAPPDATA 'PSSM\Backups'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $safe  = $Item.Name -replace '[\\/:*?"<>|]', '_'

        switch ($Item.Kind) {
            'Registry' {
                $reg = ConvertTo-RegFile $Item
                if ($reg) {
                    $file = Join-Path $dir "$stamp-registry-$safe.reg"
                    Set-Content -LiteralPath $file -Value $reg -Encoding Unicode -NoNewline -ErrorAction Stop
                } else {
                    $file = Join-Path $dir "$stamp-registry-$safe.json"
                    [pscustomobject]@{ Key = $Item.KeyPath; Name = $Item.Name; Kind = "$($Item.ValueKind)"; Value = $Item.Command } |
                        ConvertTo-Json | Set-Content -LiteralPath $file -Encoding UTF8 -ErrorAction Stop
                }
            }
            'File' {
                $file = Join-Path $dir "$stamp-startupfolder-$safe"
                Copy-Item -LiteralPath $Item.FilePath -Destination $file -ErrorAction Stop
            }
            'Task' {
                $file = Join-Path $dir "$stamp-task-$safe.xml"
                Export-ScheduledTask -TaskName $Item.Task.TaskName -TaskPath $Item.Task.TaskPath -ErrorAction Stop |
                    Set-Content -LiteralPath $file -Encoding Unicode -ErrorAction Stop
            }
        }
        return $file
    }

    function Remove-StartupEntry {
        param($Item)
        if (-not (Test-CanModify $Item)) { return }
        if ($Item.Note) { Write-Host "Note: $($Item.Note)" -ForegroundColor Yellow }
        if (-not (Confirm-Action "Permanently remove '$($Item.Name)' ($($Item.Type))? A backup is saved first.")) {
            Write-Host 'Cancelled.'
            return
        }
        try {
            $backup = Backup-StartupItem $Item
        } catch {
            Write-Host "Backup failed, nothing was removed: $($_.Exception.Message)" -ForegroundColor Red
            return
        }
        try {
            switch ($Item.Kind) {
                'Registry' {
                    $key = Open-RegistryKey $Item.KeyPath -Writable
                    if (-not $key) { throw "Registry key $($Item.KeyPath) no longer exists." }
                    try { $key.DeleteValue($Item.Name) } finally { $key.Dispose() }
                    Remove-ApprovedState $Item.ApprovedPath $Item.Name
                }
                'File' {
                    Remove-Item -LiteralPath $Item.FilePath -Force -ErrorAction Stop
                    Remove-ApprovedState $Item.ApprovedPath $Item.Name
                }
                'Task' {
                    $Item.Task | Unregister-ScheduledTask -Confirm:$false -ErrorAction Stop
                }
            }
            Write-Host "Removed '$($Item.Name)'. Backup: $backup" -ForegroundColor Green
        } catch {
            Write-Host "Could not remove '$($Item.Name)': $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    function Repair-LegacyItem {
        # PSSM 0.1 "disabled" Run entries by renaming them to _DISABLED_<name>,
        # which Windows ignores, so they kept running. Rename them back and
        # disable them properly through StartupApproved.
        param([object[]]$Items)
        $legacy = @($Items | Where-Object { $_.Kind -eq 'Registry' -and $_.Name -like "$LegacyPrefix*" })
        if ($legacy.Count -eq 0) {
            Write-Host 'No entries renamed by PSSM 0.1 were found.'
            return
        }
        Write-Host "`nThese entries were 'disabled' by PSSM 0.1 but still run at every logon:`n"
        Show-StartupItem $legacy
        if (-not (Confirm-Action "`nRestore their original names and disable them properly?")) {
            Write-Host 'Cancelled.'
            return
        }
        foreach ($item in $legacy) {
            if (-not (Test-CanModify $item)) { continue }
            $original = $item.Name.Substring($LegacyPrefix.Length)
            try {
                $key = Open-RegistryKey $item.KeyPath -Writable
                try {
                    if ($key.GetValueNames() -contains $original) {
                        Write-Host "Skipped '$($item.Name)': an entry named '$original' already exists. Remove one of them." -ForegroundColor Yellow
                        continue
                    }
                    $key.SetValue($original, $key.GetValue($item.Name, $null, 'DoNotExpandEnvironmentNames'), $key.GetValueKind($item.Name))
                    $key.DeleteValue($item.Name)
                } finally {
                    $key.Dispose()
                }
                if ($item.ApprovedPath) {
                    Set-ApprovedState -ApprovedPath $item.ApprovedPath -Name $original -Enabled $false
                    Write-Host "Restored '$original' and disabled it." -ForegroundColor Green
                } else {
                    Write-Host "Restored '$original'. It is a RunOnce entry and cannot be disabled; remove it if you do not want it." -ForegroundColor Yellow
                }
            } catch {
                Write-Host "Could not repair '$($item.Name)': $($_.Exception.Message)" -ForegroundColor Red
            }
        }
    }

    # ------------------------------------------------------------------
    # Menu
    # ------------------------------------------------------------------
    function Show-Menu {
        Clear-Host
        Write-Host '===================================='
        Write-Host " PSSM $PssmVersion - PowerShell Startup Manager"
        Write-Host '===================================='
        if ($IsAdmin) {
            Write-Host ' Running as Administrator' -ForegroundColor Green
        } else {
            Write-Host ' Not elevated: machine-wide items are read-only' -ForegroundColor Yellow
        }
        Write-Host '------------------------------------'
        Write-Host '1. List startup items'
        Write-Host '2. Disable a startup item'
        Write-Host '3. Enable a startup item'
        Write-Host '4. Remove a startup item'
        Write-Host '5. Repair items "disabled" by PSSM 0.1'
        Write-Host '6. Exit'
        Write-Host '===================================='
    }

    function Get-StartupItemWithProgress {
        Write-Host 'Reading startup items...' -ForegroundColor DarkGray
        @(Get-StartupItem)
    }

    while ($true) {
        Show-Menu
        $choice = Read-Host 'Enter your choice (1-6)'
        switch ($choice) {
            '1' {
                $items = Get-StartupItemWithProgress
                if ($items.Count -eq 0) { Write-Host 'No startup items found.' } else { Write-Host ''; Show-StartupItem $items }
            }
            '2' {
                $items = Get-StartupItemWithProgress
                $item = Select-StartupItem @($items | Where-Object { $_.Enabled -and $_.CanDisable }) 'Item to disable'
                if ($item) { Set-StartupItemState $item $false }
            }
            '3' {
                $items = Get-StartupItemWithProgress
                $item = Select-StartupItem @($items | Where-Object { -not $_.Enabled }) 'Item to enable'
                if ($item) { Set-StartupItemState $item $true }
            }
            '4' {
                $items = Get-StartupItemWithProgress
                $item = Select-StartupItem $items 'Item to remove'
                if ($item) { Remove-StartupEntry $item }
            }
            '5' {
                Repair-LegacyItem (Get-StartupItemWithProgress)
            }
            '6' { return }
            default { Write-Host 'Invalid choice. Try again.' -ForegroundColor Yellow }
        }
        [void](Read-Host "`nPress Enter to return to the menu")
    }
}
