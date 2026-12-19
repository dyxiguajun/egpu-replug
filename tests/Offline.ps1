#requires -Version 5.1
# Synthetic device trees only. Replace all boundaries before invoking recovery.
. (Join-Path $PSScriptRoot '..\Replug.ps1')
$script:PnpUtil = 'NO-HARDWARE-ACCESS'
$script:count = 0
function Assert([bool]$Ok, [string]$Label) {
    if (!$Ok) { throw "FAIL: $Label" }
    $script:count++
    Write-Host "ok $script:count - $Label"
}
function Assert-Blocked([scriptblock]$Action, [string]$Reason) {
    $errorText = ''
    try { $null = & $Action } catch { $errorText = $_.Exception.Message }
    Assert ($errorText -like "*$Reason*") "reject: $Reason"
}
function New-Tree([string]$Vendor = '10DE') {
    $script:up = [pscustomobject]@{
        Id='PCI\VEN_AAAA&DEV_BBBB&REV_01\UP'; Parent='PCI\ROOT'; Service='pci'; Present=$true
        Started=$true; PortType=9; BaseClass=6; SubClass=4; Children=@()
    }
    $script:slot = [pscustomobject]@{
        Id='PCI\VEN_AAAA&DEV_BBBB&REV_01\SLOT'; Parent=$up.Id; Service='pci'; Present=$true
        Started=$true; PortType=10; BaseClass=6; SubClass=4; Path='PCIROOT(0)#PCI(0100)'
        Children=@(); Serial='test-switch'
    }
    $up.Children = @($slot.Id)
    $script:gpu = [pscustomobject]@{
        Id="PCI\VEN_$Vendor&DEV_1234&REV_01\GPU"; Name='Example GPU'; Parent=$slot.Id
        ClassGuid=$script:DisplayClass; BaseClass=3; Present=$false; Started=$false; Code=-1
        Tunneled=$true; Path=$slot.Path+'#PCI(0000)'; ParentSerial=$slot.Serial
    }
    $script:leaf = [pscustomobject]@{
        Id='USB4\VID_AAAA&PID_BBBB\LEAF'; Parent='USB4\ROOT_DEVICE_ROUTER&VID_ABCD\ROOT'; Service='Usb4DeviceRouter'
        Name='Enclosure'; Present=$true; Started=$true; Children=@()
    }
    $script:root = [pscustomobject]@{Id=$leaf.Parent; Started=$true; Children=@($leaf.Id)}
    $script:pci = @($up,$slot)
    $script:usb = @($leaf,$root)
}

$sample = [xml]@'
<PnpUtil><Device InstanceId="PCI\VEN_1002&amp;DEV_1234&amp;REV_02\DEMO">
<ClassGuid>{4d36e968-e325-11ce-bfc1-08002be10318}</ClassGuid>
<DeviceDescription>Test</DeviceDescription><Properties>
<Property Key="DEVPKEY_Device_IsPresent"><Value>TRUE</Value></Property>
<Property Key="DEVPKEY_PciDevice_IsTunneledDevice"><Value>TRUE</Value></Property>
<Property Key="DEVPKEY_PciDevice_BaseClass"><Value>0x00000003</Value></Property>
<Property Key="DEVPKEY_Device_ProblemCode"><Value>0x0000002F</Value></Property>
</Properties></Device></PnpUtil>
'@
$parsed = ConvertFrom-PnpXml $sample
Assert ((Test-ExternalDisplay $parsed) -and (Get-GpuState $parsed) -eq 'Ejected') 'parse XML, hex values and Code 47'
Assert-Blocked { ConvertFrom-PnpXml ([xml]'<PnpUtil><Device/></PnpUtil>') } 'Incomplete device'
Assert-Blocked { Invoke-Change @('/scan-devices') } 'Read-only'
foreach ($brand in '10DE','1002','8086','ABCD') {
    New-Tree $brand
    Assert (@(Get-Candidates @($gpu) $pci).Count -eq 1) "tunneled display $brand"
    Assert ((Get-VerifiedSlot $gpu $pci).Id -eq $slot.Id) "empty slot $brand"
    $gpu.Tunneled = $false
    Assert (@(Get-Candidates @($gpu) $pci).Count -eq 0) "internal display $brand"
}
New-Tree
$gpu.Present=$true; $gpu.Code=47; $slot.Children=@($gpu.Id)
Assert ((Get-VerifiedSlot $gpu ($pci + $gpu)).Id -eq $slot.Id) 'safely ejected'
$gpu.Code=43
Assert-Blocked { Get-VerifiedSlot $gpu ($pci + $gpu) } 'GPU active'
$gpu.Started=$true; $gpu.Code=0
Assert-Blocked { Get-VerifiedSlot $gpu ($pci + $gpu) } 'GPU active'
New-Tree
$slot.Path = 'PCIROOT(0)#PCI(9999)'
Assert (@(Get-Candidates @($gpu) $pci).Count -eq 0) 'ignore stale host path'
New-Tree
$slot.Serial='replaced'
Assert-Blocked { Get-VerifiedSlot $gpu $pci } 'not verified'
New-Tree
$slot.PortType=8
Assert-Blocked { Get-VerifiedSlot $gpu $pci } 'not verified'
New-Tree
$slot.Children=@('PCI\AUDIO')
Assert-Blocked { Get-VerifiedSlot $gpu $pci } 'not empty'
New-Tree
Assert-Blocked { Get-VerifiedSlot $gpu ($pci + [pscustomobject]@{Parent=$slot.Id;Id='OTHER'}) } 'not empty'
Assert ((Get-LeafRouter $slot $pci $usb).Id -eq $leaf.Id) 'single model-matching leaf'
Assert (!(Get-LeafRouter $slot $pci ($usb + $leaf))) 'ambiguous router'
$leaf.Children=@('USB4\OTHER')
Assert (!(Get-LeafRouter $slot $pci $usb)) 'router with a downstream device'
New-Tree
$leaf.Name='USB4 Dock'
Assert (!(Get-LeafRouter $slot $pci $usb)) 'dock'
New-Tree
$up.Children += 'PCI\OTHER'
Assert (!(Get-LeafRouter $slot $pci $usb)) 'shared switch'

New-Tree
$other = $gpu.psobject.Copy()
$other.Id = 'PCI\VEN_ABCD&DEV_5678&REV_01\OLD'
function Get-PnpNodes([string[]]$Filter) {
    if ('/instanceid' -in $Filter) { if ($gpu.Present) { $gpu }; return }
    if ('/class' -in $Filter) { $gpu; $other; return }
    if ('USB4' -in $Filter) { $usb; return }
    $pci
}
$report = Start-Replug 6>&1 | Out-String
Assert ($report -like '*Multiple GPU records*' -and $report -notlike '*Dedicated slot verified*') 'check rejects ambiguous slot'
Assert-Blocked { Get-Plan $gpu } 'Multiple GPU records'
$other = $null
$report = Start-Replug 6>&1 | Out-String
Assert ($report -like '*Dedicated slot verified*') 'check verifies a unique slot'

function Start-Sleep { }
function Read-Host {
    if ($scenario -eq 'cancel') { return '' }
    if ($args[0] -like '*ROUTER*') {
        if ($scenario -eq 'skip') { return '' }
        if ($scenario -eq 'changed') { $leaf.Children=@('USB4\OTHER') }
        return 'ROUTER'
    }
    return 'ON'
}
function Invoke-Change([string[]]$Options) {
    if ($Options[0] -eq '/scan-devices') { $script:trace += 'S' }
    elseif ($Options[0] -eq '/restart-device' -and $Options[1] -eq $slot.Id) { $script:trace += 'P' }
    elseif ($Options[0] -eq '/restart-device' -and $Options[1] -eq $leaf.Id) { $script:trace += 'R' }
    else { throw 'unexpected hardware request' }
    if ($scenario -eq 'driver' -or $scenario -eq 'scan' -or ($scenario -eq 'slot' -and $trace -eq 'SP') -or $trace -eq 'SPSR') {
        $gpu.Present=$true; $gpu.Code=0; $gpu.Started=($scenario -ne 'driver')
    }
}
foreach ($case in @(@('cancel',''),@('scan','S'),@('slot','SPS'),@('skip','SPS'),@('router','SPSRS'),@('changed','SPS','isolated'),@('driver','S','Driver not ready'))) {
    New-Tree
    $scenario=$case[0]; $trace=''; $failure=''
    try { Invoke-Recovery $gpu 6>$null } catch { $failure=$_.Exception.Message }
    if ($case.Count -gt 2) { Assert ($failure -like "*$($case[2])*") "stop on $scenario" }
    elseif ($failure) { throw $failure }
    Assert ($trace -eq $case[1]) "simulation: $scenario (scans and restarts: $trace)"
}
Write-Host "All $count offline checks passed."
