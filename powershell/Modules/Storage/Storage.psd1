# Stained Glass OS: the Storage module's everyday cmdlets (Get-Disk,
# Get-Partition, Get-Volume, Get-PhysicalDisk, Get-StorageReliabilityCounter),
# written for Stained Glass OS over WMI's root\Microsoft\Windows\Storage
# classes, which wine-sg answers from the machine's disks. Our own code, not
# Microsoft's module. AGPL-3.0-or-later.
@{
    RootModule        = 'Storage.psm1'
    ModuleVersion     = '2.0.0.0'
    GUID              = '5e4b2b3a-6c1d-4f0e-9a51-3c2d7b1e0f42'
    Author            = 'Stained Glass OS'
    CompanyName       = 'Stained Glass OS'
    Copyright         = 'Stained Glass OS. AGPL-3.0-or-later.'
    Description       = 'Disks, partitions, volumes and their health, from the machine''s disks (Stained Glass OS).'
    PowerShellVersion = '5.1'
    FunctionsToExport = @('Get-Disk', 'Get-Partition', 'Get-Volume', 'Get-PhysicalDisk', 'Get-StorageReliabilityCounter')
    CmdletsToExport   = @()
    AliasesToExport   = @()
    VariablesToExport = @()
}
