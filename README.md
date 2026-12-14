PSSM v0.2 is a simple script to manage startup items in Windows via PowerShell.

Execute it by running the following command:

irm https://raw.githubusercontent.com/vallenrod/PSSM/main/PSSM.ps1 | iex

Run PowerShell as Administrator to change machine-wide items (HKLM Run keys, the All Users startup folder, most scheduled tasks).

What it covers:
- Registry Run / RunOnce keys (current user, all users, 32-bit apps)
- Startup folders (current user, all users)
- Scheduled tasks with a logon or boot trigger

Disabling uses the same mechanism as Task Manager, so the state shows up there too. Before anything is removed, a backup is saved to %LOCALAPPDATA%\PSSM\Backups.

Upgrading from v0.1: v0.1 "disabled" registry items by renaming them to _DISABLED_<name>, which does not stop them from running. Use menu option 5 to restore and properly disable them.
