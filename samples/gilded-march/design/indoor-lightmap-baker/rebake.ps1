param([string[]]$Rooms, [string]$EditorPath)
$ErrorActionPreference = 'Stop'
$project = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
if (!$EditorPath) { $EditorPath = Join-Path $project '../../bin/godot.windows.editor.x86_64.exe' }
$editor = (Resolve-Path -LiteralPath $EditorPath).Path
$valid = @('nave','lodging_e','lodging_w','wing_w_deep_7','wing_w_deep_4','wing_e_deep_7','wing_e_deep_4','wing_w_short_7','wing_w_short_4','wing_e_short_7','wing_e_short_4')
if (!$Rooms) { $Rooms = $valid }
foreach ($room in $Rooms) { if ($room -cnotin $valid) { throw "Unknown room $room" } }
$stage = Join-Path ([IO.Path]::GetTempPath()) ("WindcrownBake-"+[Guid]::NewGuid().ToString('N'))
foreach ($folder in @('fixtures','world/castle/lightmaps','world/springhouse','addons/bake_runner')) {
    New-Item -ItemType Directory -Path (Join-Path $stage $folder) -Force | Out-Null
}
Copy-Item -LiteralPath "$PSScriptRoot/workshop.cfg" -Destination "$stage/project.godot"
Copy-Item -LiteralPath "$PSScriptRoot/prepare.gd" -Destination $stage
Copy-Item -LiteralPath "$PSScriptRoot/addons/bake_runner/plugin.cfg","$PSScriptRoot/addons/bake_runner/run.gd" -Destination "$stage/addons/bake_runner"
Copy-Item -LiteralPath "$project/world/castle/windcrown.gd","$project/world/castle/stone_mesh.gd","$project/world/castle/slate.gdshader" -Destination "$stage/world/castle"
Get-ChildItem -LiteralPath "$project/world/springhouse" -File | Where-Object { $_.Name -match '\.jpg(\.import)?$' } | Copy-Item -Destination "$stage/world/springhouse"
function Run-Workshop([string]$Mode,[string]$Arguments) {
    $log = Join-Path $stage "$Mode.log"
    $job = Start-Process -FilePath $editor -ArgumentList "--path `"$stage`" --log-file `"$log`" --position -3500,-100 --resolution 800x500 $Arguments" -WindowStyle Hidden -PassThru
    $job.WaitForExit()
    if ($job.ExitCode -ne 0) { throw "$Mode failed. See $log" }
}
$originalPrep = $env:WINDCROWN_PREP_KEYS
$originalBake = $env:WINDCROWN_BAKE_KEYS
try {
    $env:WINDCROWN_BAKE_KEYS = $null
    Run-Workshop 'import' '--headless --import'
    $env:WINDCROWN_PREP_KEYS = $Rooms -join ','
    Run-Workshop 'unwrap' '--script res://prepare.gd'
    # Opening a room once lets Godot import its materials for 3D before the native
    # lightmapper starts its own synchronous texture-array import in a fresh editor.
    Run-Workshop 'materials' "--editor --single-window res://fixtures/$($Rooms[0]).tscn --max-fps 60 --quit-after 240"
    $env:WINDCROWN_BAKE_KEYS = $env:WINDCROWN_PREP_KEYS
    Run-Workshop 'bake' '--editor --single-window --language en'
    $receipt = Get-Content -LiteralPath "$stage/bake.log"
    foreach ($room in $Rooms) {
        if (!($receipt -match "^BAKED $room \.\./Surface [1-9]")) { throw "Missing lightmap for $room. See $stage" }
    }
    $target = "$project/world/castle/lightmaps"
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    foreach ($room in $Rooms) {
        foreach ($extension in @('.res','.exr','.exr.import','.lmbake')) {
            Copy-Item -LiteralPath "$stage/world/castle/lightmaps/$room$extension" -Destination $target
        }
    }
    Write-Output "Baked $($Rooms.Count) room variants. Godot imports the EXR arrays when the project opens. Workshop and logs: $stage"
} finally {
    $env:WINDCROWN_PREP_KEYS = $originalPrep
    $env:WINDCROWN_BAKE_KEYS = $originalBake
}
