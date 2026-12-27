using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Threading;
using Microsoft.Win32;

class FaqiehUpdate
{
    // Also used by Werb Setup and the running app's preflight check.
    const int PersonalFiles = 7;
    const int InspectionFailed = 8;
    const int KeepBackup = 9;
    static readonly List<string> kept = new List<string>();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int MessageBox(IntPtr owner, string message, string title, uint flags);

    // Setup replaces the whole directory. Refuse unknown top-level entries
    // and look for libraries even inside a folder owned by the installer.
    static int CheckInstallation(string root, bool uninstall)
    {
        try {
            var home = new DirectoryInfo(root);
            if ((File.GetAttributes(root) & FileAttributes.ReparsePoint) != 0) return KeepBackup;
            string inventory = Path.Combine(root, "installed.txt");
            try {
                if ((File.GetAttributes(inventory) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0)
                    return InspectionFailed;
            } catch (FileNotFoundException) {
                // Uninstall keeps personal entries and removes the inventory.
                // Only Setup can reuse the directory, and only if it is empty.
                if (File.Exists(Path.Combine(root, "Faqieh.exe")) && File.Exists(Path.Combine(root, "desktop.conf")))
                    return KeepBackup;
                if (uninstall) return InspectionFailed;
                foreach (FileSystemInfo entry in home.EnumerateFileSystemInfos()) return PersonalFiles;
                return 0;
            }
            var installed = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "installed.txt" };
            foreach (string entry in File.ReadAllLines(inventory))
                installed.Add(entry.TrimEnd('/'));
            var pending = new Stack<DirectoryInfo>();
            pending.Push(home);
            while (pending.Count > 0) {
                DirectoryInfo folder = pending.Pop();
                if ((folder.Attributes & FileAttributes.ReparsePoint) != 0) return PersonalFiles;
                foreach (FileSystemInfo entry in folder.EnumerateFileSystemInfos()) {
                    if (folder == home && !installed.Contains(entry.Name)) {
                        // Uninstall only removes the listed files and folders.
                        if (uninstall) continue;
                        return PersonalFiles;
                    }
                    switch (entry.Name.ToLowerInvariant()) {
                        case "library.sqlite3":
                        case "recovery.sqlite3":
                        case "library.id":
                        case "library.copy":
                        case "library.source":
                            return PersonalFiles;
                    }
                    if (entry is DirectoryInfo) pending.Push((DirectoryInfo)entry);
                }
            }
            return 0;
        } catch (IOException) { return InspectionFailed; }
        catch (UnauthorizedAccessException) { return InspectionFailed; }
        catch (System.Security.SecurityException) { return InspectionFailed; }
    }

    static bool WaitForExit(int id, bool close)
    {
        try {
            using (Process p = Process.GetProcessById(id)) {
                if (close) p.CloseMainWindow();
                return p.WaitForExit(60000);
            }
        } catch (ArgumentException) { return true; }
    }

    static string Hash(FileStream file)
    {
        using (SHA256 sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(file)).Replace("-", "").ToLowerInvariant();
    }

    static void MoveInstallation(string from, string to)
    {
        for (int i = 0; i < 300; i++) {
            try { Directory.Move(from, to); return; }
            catch (IOException) { Thread.Sleep(100); }
            catch (UnauthorizedAccessException) { Thread.Sleep(100); }
        }
        throw new IOException("Installation still in use");
    }

    static void StartAndCheck(string exe)
    {
        string token = Guid.NewGuid().ToString("N");
        string marker = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "com.faqieh.desktop.online", "tmp", "started-" + token);
        var start = new ProcessStartInfo(exe) { UseShellExecute = false };
        start.EnvironmentVariables["FAQIEH_UPDATE_START"] = token;
        using (Process window = Process.Start(start)) {
            for (int i = 0; i < 1200; i++) {
                if (window.HasExited) break;
                if (File.Exists(marker)) {
                    try { File.Delete(marker); } catch (IOException) { }
                    return;
                }
                Thread.Sleep(100);
            }
            if (!window.HasExited) {
                window.CloseMainWindow();
                if (!window.WaitForExit(5000)) {
                    window.Kill();
                    window.WaitForExit(5000);
                }
            }
            throw new IOException("Updated app failed to start");
        }
    }

    static void Cleanup(string folder)
    {
        // The backup may have changed while Setup ran or the app started.
        // An incomplete installation without an inventory is never disposable.
        try {
            if (CheckInstallation(folder, false) == 0 && File.Exists(Path.Combine(folder, "installed.txt")))
                Directory.Delete(folder, true);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        if (Directory.Exists(folder)) kept.Add(folder);
    }

    static void RestoreVersion(string root)
    {
        try {
            string key = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\Faqieh";
            using (RegistryKey entry = Registry.CurrentUser.OpenSubKey(key, true)) {
                if (entry == null) return;
                foreach (string line in File.ReadAllLines(Path.Combine(root, "desktop.conf")))
                    if (line.StartsWith("version=")) entry.SetValue("DisplayVersion", line.Substring(8));
            }
        } catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        catch (System.Security.SecurityException) { }
    }

    // If a persistent file lock prevents the restore, keep the existing
    // shortcuts usable until Setup can put the app back at its default path.
    static void PointShortcutsAtBackup(string root, string backup)
    {
        try {
            Type shellType = Type.GetTypeFromProgID("WScript.Shell");
            dynamic shell = Activator.CreateInstance(shellType);
            foreach (string folder in new string[] {
                Environment.GetFolderPath(Environment.SpecialFolder.Programs),
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Desktop")
            }) {
                string link = Path.Combine(folder, "Faqieh.lnk");
                if (!File.Exists(link)) continue;
                dynamic shortcut = shell.CreateShortcut(link);
                if (!String.Equals(shortcut.TargetPath, Path.Combine(root, "Faqieh.exe"), StringComparison.OrdinalIgnoreCase)) continue;
                shortcut.TargetPath = Path.Combine(backup, "Faqieh.exe");
                shortcut.WorkingDirectory = backup;
                string icon = Path.Combine(backup, "icon.ico");
                shortcut.IconLocation = (File.Exists(icon) ? icon : Path.Combine(backup, "Faqieh.exe")) + ",0";
                shortcut.Save();
            }
        } catch (Exception) { /* Still open the working copy if scripting is disabled. */ }
    }

    static int Main(string[] args)
    {
        if (args.Length == 2 && (args[0] == "--check-installation" || args[0] == "--check-uninstall"))
            return CheckInstallation(args[1], args[0] == "--check-uninstall");
        if (args.Length != 6 && args.Length != 7) return 1;
        int result;
        // Manual Setup and uninstall also take this lock. The uninstaller's
        // delayed cleanup still owns a separate handle after its parent exits.
        using (var update = new Mutex(false, @"Local\FaqiehUpdate")) {
            try {
                if (!update.WaitOne(0)) return 4;
            } catch (AbandonedMutexException) { /* The previous owner exited. */ }
            try {
                Mutex cleanup;
                if (Mutex.TryOpenExisting(@"Local\FaqiehCleanup", out cleanup)) {
                    cleanup.Dispose();
                    return 4;
                }
                result = Apply(args);
            }
            finally { update.ReleaseMutex(); }
        }
        // Let the app reopen and release the update lock before waiting for
        // the user to acknowledge a backup or an incomplete installation.
        if (kept.Count > 0) {
            // Unattended verification must fail instead of waiting for a click.
            if (Environment.GetEnvironmentVariable("FAQIEH_UPDATE_UNATTENDED") == "1")
                return result == 6 ? result : 10;
            const uint information = 0x40, foreground = 0x10000, topmost = 0x40000, right = 0x80000;
            const uint rtlReading = 0x100000;
            bool arabic = args.Length == 7 ? args[6] == "ar" :
                System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "ar";
            string message = arabic
                ? "احتفظ فقيه بهذه المجلدات. تحقّق مما إذا كانت تحتوي على ملفات شخصية."
                : "Faqieh kept these folders. Check them for personal files.";
            if (result == 6)
                message = arabic
                    ? "تعذّر إرجاع فقيه إلى مجلده الأصلي. توجد النسخة السابقة في المجلد الأول أدناه. لا تحذف أيًّا من هذه المجلدات حتى تعيد تثبيت فقيه ببرنامج التثبيت."
                    : "Faqieh could not return to its original folder. The first folder below contains the previous version. Do not delete any of these folders until you reinstall Faqieh with Setup.";
            // Embed each path left to right, including paths with Arabic usernames.
            var paths = arabic ? kept.ConvertAll(path => "\u202A" + path + "\u202C") : kept;
            MessageBox(IntPtr.Zero, message + "\n\n" + String.Join("\n", paths), arabic ? "فقيه" : "Faqieh",
                information | foreground | topmost | (arabic ? right | rtlReading : 0u));
        }
        return result;
    }

    static void Reopen(string exe)
    {
        try { Process.Start(exe); }
        catch (Exception) { /* Still return the failure code and show any recovery instructions. */ }
    }

    static int Apply(string[] args)
    {
        string root = Path.GetFullPath(args[0]).TrimEnd(Path.DirectorySeparatorChar);
        string target = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Faqieh");
        if (!String.Equals(root, target, StringComparison.OrdinalIgnoreCase)) return 2;
        string package = args[1], version = args[2];
        string backup = root + ".previous-" + Guid.NewGuid().ToString("N");
        string exe = Path.Combine(root, "Faqieh.exe");
        using (var file = new FileStream(package, FileMode.Open, FileAccess.Read, FileShare.Read)) {
            if (Hash(file) != args[3]) return 3;
            if (!WaitForExit(Int32.Parse(args[4]), true) || !WaitForExit(Int32.Parse(args[5]), false)) return 4;
            // Files may have changed since the running app checked the folder.
            int check = CheckInstallation(root, false);
            if (check != 0) {
                Reopen(exe);
                return check;
            }
            bool moved = false;
            try {
                MoveInstallation(root, backup);
                moved = true;
                var installer = new ProcessStartInfo(package, "--silent") { UseShellExecute = false };
                installer.EnvironmentVariables["FAQIEH_UPDATE_SETUP"] = "1";
                using (Process setup = Process.Start(installer)) {
                    setup.WaitForExit();
                    if (setup.ExitCode != 0) throw new IOException("Installation failed");
                }
                file.Close();
                if (!File.Exists(exe) || !File.Exists(Path.Combine(root, "app", "server.rb")) ||
                    !File.Exists(Path.Combine(root, "runtime", "bin", "ruby.exe")) ||
                    !File.Exists(Path.Combine(root, "werb-serve.exe")) ||
                    Array.IndexOf(File.ReadAllLines(Path.Combine(root, "desktop.conf")), "version=" + version) < 0)
                    throw new IOException("Incomplete installation");
                StartAndCheck(exe);
            } catch (Exception) {
                if (moved) {
                    string incomplete = root + ".incomplete-" + Guid.NewGuid().ToString("N");
                    try {
                        if (Directory.Exists(root)) MoveInstallation(root, incomplete);
                        MoveInstallation(backup, root);
                    } catch (IOException) {
                        // A lingering file lock must not prevent opening the last known good app.
                        RestoreVersion(backup);
                        PointShortcutsAtBackup(root, backup);
                        kept.Add(backup);
                        if (Directory.Exists(incomplete)) kept.Add(incomplete);
                        Reopen(Path.Combine(backup, "Faqieh.exe"));
                        return 6;
                    }
                    RestoreVersion(root);
                    Cleanup(incomplete);
                }
                Reopen(exe);
                return 5;
            }
            Cleanup(backup);
        }
        return 0;
    }
}
