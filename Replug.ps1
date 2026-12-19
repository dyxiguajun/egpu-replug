#requires -Version 5.1
<#
.SYNOPSIS
    Inspect tunneled external GPUs. Use -Recover to request interactive recovery.
.DESCRIPTION
    No saved instance IDs, vendor tools or background processes. The default
    command is read-only. Only handles known tunneled PCI display devices.
#>
[CmdletBinding()]
param([switch]$Recover, [switch]$Interactive)

$ErrorActionPreference = 'Stop'
$script:PnpUtil = Join-Path ([Environment]::SystemDirectory) 'pnputil.exe'
$script:DisplayClass = '{4d36e968-e325-11ce-bfc1-08002be10318}'

function ConvertFrom-PnpXml([xml]$Document) {
    if ($Document.DocumentElement.Name -ne 'PnpUtil') { throw 'Invalid PnPUtil output.' }
    foreach ($d in $Document.SelectNodes('/PnpUtil/Device')) {
        $p = @{}
        foreach ($property in $d.SelectNodes('Properties/Property')) { $p[$property.Key] = $property.Value }
        if (!$d.InstanceId -or $p.DEVPKEY_Device_IsPresent -notin 'TRUE','FALSE','1','0') {
            throw 'Incomplete device properties. A recent Windows 11 PnPUtil is required.'
        }
        $code = -1
        if ($null -ne $p.DEVPKEY_Device_ProblemCode) { $code = [int]$p.DEVPKEY_Device_ProblemCode }
        $relations = "Children/Child | Properties/Property[@Key='DEVPKEY_Device_Children' or @Key='DEVPKEY_Device_BusRelations']/Value"
        $paths = @($p.DEVPKEY_Device_LocationPaths | Where-Object { $_ -like 'PCIROOT(*)*' })
        [pscustomobject]@{
            Id           = $d.InstanceId
            Name         = if ($p.DEVPKEY_Device_FriendlyName) { $p.DEVPKEY_Device_FriendlyName } else { $d.DeviceDescription }
            ClassGuid    = $d.ClassGuid
            Parent       = $d.Parent
            Children     = @($d.SelectNodes($relations) | ForEach-Object { $_.InnerText } | Sort-Object -Unique)
            Path         = $paths[0]
            Present      = $p.DEVPKEY_Device_IsPresent -in 'TRUE','1'
            Tunneled     = $p.DEVPKEY_PciDevice_IsTunneledDevice -in 'TRUE','1'
            Code         = $code
            Started      = $code -eq 0 -and ([int]$p.DEVPKEY_Device_DevNodeStatus -band 8) -and
                           $p.DEVPKEY_Device_IsRebootRequired -in 'FALSE','0'
            BaseClass    = [int]$p.DEVPKEY_PciDevice_BaseClass
            SubClass     = [int]$p.DEVPKEY_PciDevice_SubClass
            PortType     = [int]$p.DEVPKEY_PciDevice_DeviceType
            Service      = $p.DEVPKEY_Device_Service
            Serial       = $p.DEVPKEY_PciDevice_SerialNumber
            ParentSerial = $p.DEVPKEY_PciDevice_ParentSerialNumber
        }
    }
}

function Get-PnpNodes([string[]]$Filter) {
    $raw = & $script:PnpUtil /enum-devices @Filter /relations /properties /format xml
    if ($LASTEXITCODE -ne 0) { throw "PnPUtil query failed ($LASTEXITCODE). Check Windows 11 / XML support." }
    ConvertFrom-PnpXml ([xml]($raw -join "`n"))
}

function Test-ExternalDisplay($Node) {
    # A discrete laptop GPU is not an eGPU. Never infer tunneling from the brand.
    return ($Node.Id -match '^PCI\\VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4}&' -and
            $Node.ClassGuid -eq $script:DisplayClass -and $Node.BaseClass -eq 3 -and $Node.Tunneled)
}

function Test-SlotMatch($Gpu, $Slot) {
    if (!$Slot -or !$Slot.Path -or $Gpu.Parent -ne $Slot.Id) { return $false }
    if ($Gpu.ParentSerial -and $Gpu.ParentSerial -ne $Slot.Serial) { return $false }
    # Identical enclosure IDs can occur in stale records from other host ports.
    return ($Gpu.Path -match ('^' + [regex]::Escape($Slot.Path) + '#PCI\([0-9A-F]{4}\)$'))
}

function Get-Candidates($Displays, $Pci) {
    $external = @($Displays | Where-Object { Test-ExternalDisplay $_ })
    foreach ($gpu in $external) {
        if ($gpu.Present) { $gpu; continue }
        $slot = $Pci | Where-Object Id -eq $gpu.Parent
        if (!(Test-SlotMatch $gpu $slot)) { continue }
        if ($external | Where-Object { $_.Present -and $_.Parent -eq $gpu.Parent }) { continue }
        $gpu
    }
}

function Get-GpuState($Gpu) {
    if (!$Gpu -or !$Gpu.Present) { return 'Disconnected' }
    if ($Gpu.Code -eq 47) { return 'Ejected' }
    if ($Gpu.Started) { return 'Started' }
    return 'Present'
}

function Test-SwitchPort($Node, [int]$Type) {
    return ($Node.Present -and $Node.Started -and $Node.Service -eq 'pci' -and
            $Node.Id -match '^PCI\\VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4}&' -and
            $Node.BaseClass -eq 6 -and $Node.SubClass -eq 4 -and $Node.PortType -eq $Type)
}

function Get-VerifiedSlot($Gpu, $Pci) {
    if (!(Test-ExternalDisplay $Gpu)) { throw 'Not a tunneled PCI display adapter.' }
    if ((Get-GpuState $Gpu) -notin 'Ejected','Disconnected') { throw 'GPU active. No reset.' }
    $slot = $Pci | Where-Object Id -eq $Gpu.Parent
    $up = $Pci | Where-Object Id -eq $slot.Parent
    # PCI_DEVICE_TYPE: 10 = downstream switch, 9 = upstream switch. Never a root port.
    if (!(Test-SlotMatch $Gpu $slot) -or !(Test-SwitchPort $slot 10) -or
        !(Test-SwitchPort $up 9) -or $slot.Id -notin $up.Children) {
        throw 'The original external PCIe path is not verified. No reset.'
    }
    $live = $Pci | Where-Object Id -eq $Gpu.Id
    $peers = @($Pci | Where-Object Parent -eq $slot.Id)
    if ($live) {
        if ($live.Code -ne 47 -or !(Test-ExternalDisplay $live) -or !(Test-SlotMatch $live $slot) -or
            $peers.Count -ne 1 -or $slot.Children.Count -ne 1 -or $slot.Children[0] -ne $live.Id) {
            throw 'Card active, slot shared or state changed. No reset.'
        }
    } elseif ($Gpu.Present -or $slot.Children.Count -or $peers.Count) {
        throw 'The slot is not empty. Other functions (including HDMI audio) block recovery.'
    }
    return $slot
}

function Get-LeafRouter($Slot, $Pci, $Usb4) {
    # Cross-bus VID/PID is a heuristic, not proof of physical identity. Require
    # an isolated one-slot switch, one matching router, and separate consent.
    $up = $Pci | Where-Object Id -eq $Slot.Parent
    if ($up.Children.Count -ne 1 -or $up.Children[0] -ne $Slot.Id -or
        @($Pci | Where-Object Parent -eq $up.Id).Count -ne 1) { return }
    if ($up.Id -notmatch '^PCI\\VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})&') { return }
    $prefix = "PCI\VEN_$($Matches[1])&DEV_$($Matches[2])&"
    $routerPrefix = "USB4\VID_$($Matches[1])&PID_$($Matches[2])\"
    if (!$Slot.Id.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return }
    $switches = @($Pci | Where-Object { $_.Id -like "$prefix*" -and $_.PortType -eq 9 })
    $routers = @($Usb4 | Where-Object { $_.Id -like "$routerPrefix*" })
    if ($switches.Count -ne 1 -or $routers.Count -ne 1) { return }
    $leaf = $routers[0]
    if (!$leaf.Started -or !$leaf.Present -or $leaf.Service -ne 'Usb4DeviceRouter' -or
        $leaf.Parent -notmatch '^USB4\\(ROOT_DEVICE_ROUTER&|VID_)' -or $leaf.Children.Count -or
        @($Usb4 | Where-Object Parent -eq $leaf.Id).Count -or $leaf.Name -match 'dock|hub') { return }
    $parent = $Usb4 | Where-Object Id -eq $leaf.Parent
    if (!$parent.Started -or $leaf.Id -notin $parent.Children) { return }
    # For a daisy chain, the next switch must also match the router's parent.
    if ($parent.Id -match '^USB4\\VID_([0-9A-F]{4})&PID_([0-9A-F]{4})\\') {
        $outer = $Pci | Where-Object Id -eq $up.Parent
        $outerPrefix = "PCI\VEN_$($Matches[1])&DEV_$($Matches[2])&"
        if (!(Test-SwitchPort $outer 10) -or $outer.Id -notlike "$outerPrefix*" -or
            $outer.Children.Count -ne 1 -or $outer.Children[0] -ne $up.Id) { return }
    } elseif ($parent.Id -notlike 'USB4\ROOT_DEVICE_ROUTER&*') { return }
    return $leaf
}

function Get-Inventory {
    $displays = @(Get-PnpNodes @('/bus','PCI','/class',$script:DisplayClass))
    $pci = @(Get-PnpNodes @('/connected','/bus','PCI'))
    if (!$pci.Count) { throw 'No live PCI data. Recovery unavailable.' }
    [pscustomobject]@{ Pci = $pci; Gpus = @(Get-Candidates $displays $pci | Sort-Object Name,Path,Id) }
}

function Get-InventorySlot($Gpu, $Inventory) {
    if (@($Inventory.Gpus | Where-Object Parent -eq $Gpu.Parent).Count -ne 1) {
        throw 'Multiple GPU records on the same slot. Cannot verify the intended card.'
    }
    Get-VerifiedSlot $Gpu $Inventory.Pci
}

function Get-Plan($Selected, [switch]$Router) {
    # Query everything again after a prompt. No device ID is accepted from the CLI.
    if ($Router) { $usb = @(Get-PnpNodes @('/connected','/bus','USB4')) }
    $inv = Get-Inventory
    $gpu = $inv.Gpus | Where-Object { $_.Id -eq $Selected.Id -and $_.Parent -eq $Selected.Parent -and $_.Path -eq $Selected.Path }
    if (!$gpu -or (Get-GpuState $gpu) -notin 'Disconnected','Ejected') {
        throw 'GPU status or connection changed. Check again. No further resets.'
    }
    $slot = Get-InventorySlot $gpu $inv
    if ($Router) {
        $leaf = Get-LeafRouter $slot $inv.Pci $usb
        if (!$leaf) { throw 'No unique, isolated USB4 router candidate. Stopping.' }
        return $leaf
    }
    return $slot
}

function Invoke-Change([string[]]$Options) {
    if (!$Recover) { throw 'Read-only mode.' }
    & $script:PnpUtil @Options | Out-Host
    $rc = $LASTEXITCODE
    if ($rc -in 3010,1641) { throw "Windows requested a reboot ($rc). Stopping; no automatic reboot." }
    if ($rc -ne 0) { throw "PnPUtil $($Options[0]) failed ($rc). No further actions." }
}

function Wait-ForGpu($Selected, [int]$Attempts) {
    # Once enumerated, leave the link alone even if the driver fails to start.
    $seen = $false
    for ($i = 0; $i -lt $Attempts; $i++) {
        $card = Get-PnpNodes @('/connected','/instanceid',$Selected.Id)
        $state = Get-GpuState $card
        if ($state -eq 'Started') { Write-Host 'Windows reports the eGPU started.' -ForegroundColor Green; return $true }
        if ($state -eq 'Present' -and !$seen) {
            Write-Host 'GPU detected. Waiting for the driver; resets stopped.'
            $seen = $true
            $Attempts = $i + 16
        }
        if ($i + 1 -lt $Attempts) { Start-Sleep -Seconds 2 }
    }
    if ($seen) { throw "Driver not ready. Last state: $state (PnP code $($card.Code))." }
    return $false
}

function Invoke-Recovery($Selected) {
    if ((Get-GpuState $Selected) -eq 'Started') { Write-Host 'Already started. No changes.'; return }
    if ((Get-GpuState $Selected) -eq 'Present') {
        if (!(Wait-ForGpu $Selected 1)) { throw 'GPU state changed. Run the check again.' }
        return
    }
    Write-Host "Selected: $($Selected.Name) at $($Selected.Path)"
    Write-Host 'Power on the eGPU. Save work, stop external I/O and close GPU applications.'
    Write-Host 'ON allows a hardware scan and one restart of the verified PCIe slot.'
    if ((Read-Host 'Type ON to continue, or Enter to cancel') -ne 'ON') { Write-Host 'Cancelled.'; return }
    if (Wait-ForGpu $Selected 1) { return }
    Write-Host '[1] Scanning for hardware changes...'
    Invoke-Change @('/scan-devices')
    if (Wait-ForGpu $Selected 3) { return }
    $slot = Get-Plan $Selected
    Write-Host '[2] Restarting only the dedicated PCIe slot...'
    Invoke-Change @('/restart-device',$slot.Id)
    Start-Sleep -Seconds 3
    Invoke-Change @('/scan-devices')
    if (Wait-ForGpu $Selected 7) { return }

    $leaf = Get-Plan $Selected -Router
    Write-Host "[3] Optional USB4 device router: $($leaf.Name)  $($leaf.Id)" -ForegroundColor Yellow
    Write-Host 'Model and topology match only. Confirm this is your dedicated eGPU enclosure, NOT a dock.'
    Write-Host 'Other devices may disconnect. If unsure, press Enter to stop.'
    if ((Read-Host 'Type ROUTER to restart that device once') -ne 'ROUTER') {
        Write-Host 'Router skipped. GPU has not returned.'; return
    }
    if (Wait-ForGpu $Selected 1) { return }
    $fresh = Get-Plan $Selected -Router
    if ($fresh.Id -ne $leaf.Id -or $fresh.Parent -ne $leaf.Parent) { throw 'Router changed. No reset.' }
    Invoke-Change @('/restart-device',$fresh.Id)
    Start-Sleep -Seconds 5
    Invoke-Change @('/scan-devices')
    if (!(Wait-ForGpu $Selected 15)) { throw 'GPU not detected. No host or root port reset will be attempted.' }
}

function Start-Replug {
    Write-Host 'eGPU Replug | Thunderbolt / USB4' -ForegroundColor Cyan
    if (!$Recover) { Write-Host 'Check only. No scans, resets or saved device IDs.' }
    $inv = Get-Inventory
    if (!$inv.Gpus.Count) {
        Write-Host 'No matching tunneled GPU. Check enclosure power and the original port.'
        Write-Host 'Windows must have recognized the GPU here at least once.'
        return
    }
    for ($i = 0; $i -lt $inv.Gpus.Count; $i++) {
        $g = $inv.Gpus[$i]
        $state = Get-GpuState $g
        if ($state -eq 'Present') { $state += " (PnP $($g.Code))" }
        Write-Host "[$($i+1)] $($g.Name) - $state"
        Write-Host "    $($g.Path)"
        if (!$Recover -and $state -in 'Disconnected','Ejected') {
            try { $null = Get-InventorySlot $g $inv; Write-Host '    Dedicated slot verified.' }
            catch { Write-Host "    $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }
    if (!$Recover) { return }
    $n = 1
    if ($inv.Gpus.Count -gt 1) {
        $choice = Read-Host 'Select the external GPU number or Enter to cancel'
        if (!$choice) { return }
        if (![int]::TryParse($choice, [ref]$n) -or $n -lt 1 -or $n -gt $inv.Gpus.Count) { throw 'Invalid selection.' }
    }
    Invoke-Recovery $inv.Gpus[$n-1]
}

# Dot-sourcing loads definitions only, so the offline tests never start recovery.
if ($MyInvocation.InvocationName -eq '.') { return }
$exitCode = 0
$mutex = $null
$locked = $false
try {
    if ($Recover) {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Recover -Interactive'
            $child = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $arguments -Verb RunAs -Wait -PassThru
            $Interactive = $false
            exit $child.ExitCode
        }
        $mutex = [Threading.Mutex]::new($false,'Global\eGPU-Replug-Recovery')
        try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw 'Another recovery is running.' }
    }
    Start-Replug
} catch {
    Write-Host "Stopped: $($_.Exception.Message)" -ForegroundColor Yellow
    $exitCode = 1
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    if ($Interactive) { $null = Read-Host 'Press Enter to close' }
}
exit $exitCode
