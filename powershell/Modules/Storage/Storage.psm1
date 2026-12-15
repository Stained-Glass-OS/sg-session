# Stained Glass OS: Get-Disk, Get-Partition, Get-Volume, Get-PhysicalDisk and
# Get-StorageReliabilityCounter, as Windows' Storage module has them, over
# WMI's root\Microsoft\Windows\Storage (MSFT_Disk, MSFT_Partition,
# MSFT_Volume, MSFT_PhysicalDisk, MSFT_StorageReliabilityCounter) -- through
# CIM (wine-sg's mi.dll), as Windows' module does; WbemScripting where there is
# no CIM layer (a wine-sg older than mi.dll). What a disk
# answers anyone (model, size, partitions) is anyone's; its health counters
# (SMART) are an administrator's, as on Windows. Our own code. AGPL-3.0-or-later.

enum HealthStatus { Healthy = 0; Warning = 1; Unhealthy = 2; Unknown = 5 }
enum PartitionStyle { RAW = 0; MBR = 1; GPT = 2 }
enum BusType {
    Unknown = 0; SCSI = 1; ATAPI = 2; ATA = 3; IEEE1394 = 4; SSA = 5; FibreChannel = 6; USB = 7; RAID = 8
    iSCSI = 9; SAS = 10; SATA = 11; SD = 12; MMC = 13; Virtual = 14; FileBackedVirtual = 15; StorageSpaces = 16
    NVMe = 17; SCM = 18; UFS = 19
}
enum MediaType { Unspecified = 0; HDD = 3; SSD = 4; SCM = 5 }
enum DriveType { Unknown = 0; InvalidRootPath = 1; Removable = 2; Fixed = 3; Remote = 4; CDROM = 5; RAMDisk = 6 }

# CIM where Wine has its MI layer (mi.dll, wine-sg 10.0-1330); asked first,
# not tried and caught: a caught error still lands in a caller's -ErrorVariable
$script:SGHasCim = Test-Path -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'mi.dll')

function Get-SGStorageInstance([string]$Class) {
    if ($script:SGHasCim) {
        foreach ($o in Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName $Class -ErrorAction Ignore) {
            $h = [ordered]@{}
            foreach ($p in $o.CimInstanceProperties) { $h[$p.Name] = $p.Value }
            $h
        }
        return
    }
    $locator = New-Object -ComObject WbemScripting.SWbemLocator
    $services = $locator.ConnectServer('.', 'root\Microsoft\Windows\Storage')
    foreach ($o in $services.ExecQuery("SELECT * FROM $Class")) {
        $h = [ordered]@{}
        foreach ($p in $o.Properties_) { $h[$p.Name] = $p.Value }
        $h
    }
}

# a uint32 WMI value, as CIM hands it or as WbemScripting does (a VT_I4: -1 for 0xffffffff)
function ConvertTo-SGUInt32($Value) { if ($null -eq $Value) { return [uint32]0 }; [uint32]([int64]$Value -band 0xffffffffL) }

function New-SGStorageObject([System.Collections.IDictionary]$Values, [string]$Class, [string[]]$Display) {
    $obj = [pscustomobject]$Values
    $obj.PSObject.TypeNames.Insert(0, "Microsoft.Management.Infrastructure.CimInstance#ROOT/Microsoft/Windows/Storage/$Class")
    $obj.PSObject.TypeNames.Insert(0, "Microsoft.Management.Infrastructure.CimInstance#$Class")
    $set = New-Object System.Management.Automation.PSPropertySet('DefaultDisplayPropertySet', [string[]]$Display)
    $obj | Add-Member -MemberType MemberSet -Name PSStandardMembers -Value ([System.Management.Automation.PSMemberInfo[]]@($set)) -Force
    $obj
}

function Write-SGNotFound([string]$Class, [string]$Property, $Value) {
    Write-Error -Message "No $Class objects found with property '$Property' equal to '$Value'.  Verify the value of the property and retry." `
        -Category ObjectNotFound -TargetObject $Value
}

function Get-Disk {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)] [Alias('DeviceId', 'DiskNumber')] [uint32[]] $Number,
        [string[]] $FriendlyName,
        [string[]] $SerialNumber
    )
    process {
        $all = foreach ($d in Get-SGStorageInstance 'MSFT_Disk') {
            $v = [ordered]@{
                Number             = (ConvertTo-SGUInt32 $d.Number)
                FriendlyName       = $d.FriendlyName
                SerialNumber       = $d.SerialNumber
                HealthStatus       = [HealthStatus][int]$d.HealthStatus
                OperationalStatus  = if ($d.IsOffline) { 'Offline' } else { 'Online' }
                Size               = [uint64]$d.Size
                PartitionStyle     = [PartitionStyle][int]$d.PartitionStyle
                BusType            = [BusType][int]$d.BusType
                Model              = $d.Model
                FirmwareVersion    = $d.FirmwareVersion
                NumberOfPartitions = (ConvertTo-SGUInt32 $d.NumberOfPartitions)
                IsBoot             = [bool]$d.IsBoot
                IsSystem           = [bool]$d.IsSystem
                IsOffline          = [bool]$d.IsOffline
                IsReadOnly         = [bool]$d.IsReadOnly
                LogicalSectorSize  = (ConvertTo-SGUInt32 $d.LogicalSectorSize)
                PhysicalSectorSize = (ConvertTo-SGUInt32 $d.PhysicalSectorSize)
                Guid               = $d.Guid
                Signature          = (ConvertTo-SGUInt32 $d.Signature)
                Path               = $d.Path
                ObjectId           = $d.ObjectId
            }
            New-SGStorageObject $v 'MSFT_Disk' @('Number', 'FriendlyName', 'SerialNumber', 'HealthStatus', 'OperationalStatus', 'Size', 'PartitionStyle')
        }
        $all = $all | Sort-Object Number
        if ($PSBoundParameters.ContainsKey('Number')) {
            foreach ($n in $Number) {
                $m = $all | Where-Object Number -eq $n
                if ($m) { $m } else { Write-SGNotFound 'MSFT_Disk' 'Number' $n }
            }
        }
        elseif ($FriendlyName) { $all | Where-Object { $f = $_.FriendlyName; $FriendlyName | Where-Object { $f -like $_ } } }
        elseif ($SerialNumber) { $all | Where-Object { $s = $_.SerialNumber; $SerialNumber | Where-Object { $s -like $_ } } }
        else { $all }
    }
}

function Get-Partition {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('Number')] [uint32[]] $DiskNumber,
        [uint32[]] $PartitionNumber,
        [Parameter(ValueFromPipelineByPropertyName)] [char[]] $DriveLetter
    )
    process {
        $all = foreach ($p in Get-SGStorageInstance 'MSFT_Partition') {
            $letter = if ([int]$p.DriveLetter) { [char][int]$p.DriveLetter } else { [char]0 }
            $v = [ordered]@{
                DiskNumber      = (ConvertTo-SGUInt32 $p.DiskNumber)
                PartitionNumber = (ConvertTo-SGUInt32 $p.PartitionNumber)
                DriveLetter     = $letter
                Offset          = [uint64]$p.Offset
                Size            = [uint64]$p.Size
                Type            = $p.Type
                GptType         = $p.GptType
                MbrType         = if ($p.GptType) { $null } else { [uint16]$p.MbrType }
                Guid            = $p.Guid
                IsActive        = [bool]$p.IsActive
                IsBoot          = [bool]$p.IsBoot
                IsHidden        = [bool]$p.IsHidden
                IsOffline       = [bool]$p.IsOffline
                IsReadOnly      = [bool]$p.IsReadOnly
                IsSystem        = [bool]$p.IsSystem
                DiskPath        = "\\?\PhysicalDrive$($p.DiskNumber)"
                ObjectId        = $p.ObjectId
            }
            New-SGStorageObject $v 'MSFT_Partition' @('DiskNumber', 'PartitionNumber', 'DriveLetter', 'Offset', 'Size', 'Type')
        }
        $all = $all | Sort-Object DiskNumber, Offset
        if ($PSBoundParameters.ContainsKey('DiskNumber')) { $all = $all | Where-Object { $DiskNumber -contains $_.DiskNumber } }
        if ($PartitionNumber) { $all = $all | Where-Object { $PartitionNumber -contains $_.PartitionNumber } }
        if ($DriveLetter) {
            foreach ($l in $DriveLetter) {
                $m = $all | Where-Object { [string]$_.DriveLetter -eq [string]$l }
                if ($m) { $m } else { Write-SGNotFound 'MSFT_Partition' 'DriveLetter' $l }
            }
        }
        else { $all }
    }
}

function Get-Volume {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)] [char[]] $DriveLetter,
        [string[]] $FileSystemLabel
    )
    process {
        $all = foreach ($o in Get-SGStorageInstance 'MSFT_Volume') {
            $v = [ordered]@{
                DriveLetter       = if ([int]$o.DriveLetter) { [char][int]$o.DriveLetter } else { [char]0 }
                FriendlyName      = $o.FileSystemLabel
                FileSystemType    = $o.FileSystem
                DriveType         = [DriveType][int]$o.DriveType
                HealthStatus      = [HealthStatus][int]$o.HealthStatus
                OperationalStatus = 'OK'
                SizeRemaining     = [uint64]$o.SizeRemaining
                Size              = [uint64]$o.Size
                FileSystem        = $o.FileSystem
                FileSystemLabel   = $o.FileSystemLabel
                Path              = $o.Path
                UniqueId          = $o.UniqueId
                ObjectId          = $o.ObjectId
            }
            New-SGStorageObject $v 'MSFT_Volume' @('DriveLetter', 'FriendlyName', 'FileSystemType', 'DriveType', 'HealthStatus', 'OperationalStatus', 'SizeRemaining', 'Size')
        }
        $all = $all | Sort-Object DriveLetter
        if ($DriveLetter) {
            foreach ($l in $DriveLetter) {
                if (-not [int]$l) { continue }
                $m = $all | Where-Object { [string]$_.DriveLetter -eq [string]$l }
                if ($m) { $m } else { Write-SGNotFound 'MSFT_Volume' 'DriveLetter' $l }
            }
        }
        elseif ($FileSystemLabel) { $all | Where-Object { $l = $_.FileSystemLabel; $FileSystemLabel | Where-Object { $l -like $_ } } }
        else { $all }
    }
}

function Get-PhysicalDisk {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)] [string[]] $FriendlyName,
        [string[]] $SerialNumber,
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('Number', 'DeviceNumber')] [string[]] $DeviceId
    )
    process {
        $all = foreach ($d in Get-SGStorageInstance 'MSFT_PhysicalDisk') {
            $v = [ordered]@{
                DeviceId           = [string]$d.DeviceId
                FriendlyName       = $d.FriendlyName
                SerialNumber       = $d.SerialNumber
                MediaType          = [MediaType][int]$d.MediaType
                CanPool            = [bool]$d.CanPool
                OperationalStatus  = 'OK'
                HealthStatus       = [HealthStatus][int]$d.HealthStatus
                Usage              = 'Auto-Select'
                Size               = [uint64]$d.Size
                BusType            = [BusType][int]$d.BusType
                Model              = $d.Model
                FirmwareVersion    = $d.FirmwareVersion
                LogicalSectorSize  = [uint64]$d.LogicalSectorSize
                PhysicalSectorSize = [uint64]$d.PhysicalSectorSize
                SpindleSpeed       = (ConvertTo-SGUInt32 $d.SpindleSpeed)
                ObjectId           = "\\?\PhysicalDrive$($d.DeviceId)"
            }
            New-SGStorageObject $v 'MSFT_PhysicalDisk' @('DeviceId', 'FriendlyName', 'SerialNumber', 'MediaType', 'CanPool', 'OperationalStatus', 'HealthStatus', 'Usage', 'Size')
        }
        $all = $all | Sort-Object { [int]$_.DeviceId }
        if ($DeviceId) { $all | Where-Object { $DeviceId -contains $_.DeviceId } }
        elseif ($FriendlyName) { $all | Where-Object { $f = $_.FriendlyName; $FriendlyName | Where-Object { $f -like $_ } } }
        elseif ($SerialNumber) { $all | Where-Object { $s = $_.SerialNumber; $SerialNumber | Where-Object { $s -like $_ } } }
        else { $all }
    }
}

function Get-StorageReliabilityCounter {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('DeviceId', 'Number')] [string[]] $PhysicalDisk
    )
    process {
        # an administrator's: the counters come from the disk itself (SMART)
        $all = foreach ($c in Get-SGStorageInstance 'MSFT_StorageReliabilityCounter') {
            $v = [ordered]@{
                DeviceId              = [string]$c.DeviceId
                Temperature           = [byte]$c.Temperature
                ReadErrorsUncorrected = [uint64]$c.ReadErrorsUncorrected
                Wear                  = [byte]$c.Wear
                PowerOnHours          = (ConvertTo-SGUInt32 $c.PowerOnHours)
                StartStopCycleCount   = (ConvertTo-SGUInt32 $c.StartStopCycleCount)
                LoadUnloadCycleCount  = (ConvertTo-SGUInt32 $c.LoadUnloadCycleCount)
                ObjectId              = $c.ObjectId
            }
            New-SGStorageObject $v 'MSFT_StorageReliabilityCounter' @('DeviceId', 'Temperature', 'ReadErrorsUncorrected', 'Wear', 'PowerOnHours')
        }
        $wanted = if ($PhysicalDisk) { $PhysicalDisk } else { (Get-PhysicalDisk).DeviceId }
        foreach ($d in $wanted) {
            $m = $all | Where-Object DeviceId -eq ([string]$d)
            if ($m) { $m }
            else {
                Write-Error -Message 'Access to a CIM resource was not available to the client.' -Category PermissionDenied -TargetObject $d
            }
        }
    }
}

Export-ModuleMember -Function Get-Disk, Get-Partition, Get-Volume, Get-PhysicalDisk, Get-StorageReliabilityCounter
