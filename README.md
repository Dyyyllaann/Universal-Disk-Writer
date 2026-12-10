# Universal Disk Writer — Beta 1.3

Created by Dylan. This beta uses a themed Windows PowerShell 5.1 and WPF interface.

## Run

1. Download and extract `UniversalDiskWriter-beta-1.3.zip`.
2. Double-click `Run Universal Disk Writer.vbs` to open the app without a PowerShell console window. The `.bat` launcher also starts the hidden launcher.
3. Approve the Windows administrator prompt required for raw disk access. Windows will still show this UAC prompt.
4. Select a USB target and ISO. The app checks ISO markers and calculates SHA-256 before enabling the write.
5. Review the drive model, capacity, connection, drive letters, and checksum. Type `ERASE` to confirm.
6. Wait for write and byte-for-byte read-back verification to finish before removing the drive.

## Beta 1.3 features

- Violet, Ocean, Emerald, and Rose theme choices saved in `config.json`.
- ISO 9660, El Torito, and hybrid MBR preflight indicators plus SHA-256.
- Selected drive model, capacity, bus type, and mounted drive letters.
- Read-back verification of the full image after writing.
- Diagnostic logs for ISO inspections and write operations, including checksums, target details, timestamps, errors, and final result. Click **View logs** to open `%LOCALAPPDATA%\UniversalDiskWriter\Logs`.
- USB drives listed by default; internal drives can be shown from the checkbox.
- Hidden PowerShell console at startup and after the administrator relaunch.

## Important

Writing overwrites the selected physical disk. Check the selected disk carefully. A cancelled or interrupted write may leave it unusable. Boot marker detection is advisory and cannot guarantee that an image will boot. Images larger than the selected target are blocked. Windows still displays its administrator approval prompt.

The root-level `UniversalDiskWriter.exe` is a legacy Beta 1.1 build. Use the Beta 1.3 ZIP package for this release.

