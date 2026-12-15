using System;
using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Threading;

class FaqiehUpdate
{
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

    static int Main(string[] args)
    {
        if (args.Length != 6) return 1;
        string root = Path.GetFullPath(args[0]).TrimEnd(Path.DirectorySeparatorChar);
        string target = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Faqieh");
        if (!String.Equals(root, target, StringComparison.OrdinalIgnoreCase)) return 2;
        string package = args[1], version = args[2];
        string backup = root + ".previous-" + Guid.NewGuid().ToString("N");
        string exe = Path.Combine(root, "Faqieh.exe");
        using (var file = new FileStream(package, FileMode.Open, FileAccess.Read, FileShare.Read)) {
            if (Hash(file) != args[3]) return 3;
            if (!WaitForExit(Int32.Parse(args[4]), true) || !WaitForExit(Int32.Parse(args[5]), false)) return 4;
            bool moved = false;
            try {
                for (int i = 0; i < 100; i++) {
                    try { Directory.Move(root, backup); moved = true; break; }
                    catch (IOException) { Thread.Sleep(100); }
                    catch (UnauthorizedAccessException) { Thread.Sleep(100); }
                }
                if (!moved) throw new IOException("Installation still in use");
                using (Process setup = Process.Start(new ProcessStartInfo(package, "--silent") { UseShellExecute = false })) {
                    setup.WaitForExit();
                    if (setup.ExitCode != 0) throw new IOException("Installation failed");
                }
                if (!File.Exists(exe) || !File.Exists(Path.Combine(root, "app", "server.rb")) ||
                    Array.IndexOf(File.ReadAllLines(Path.Combine(root, "desktop.conf")), "version=" + version) < 0)
                    throw new IOException("Incomplete installation");
                Process.Start(exe);
            } catch (Exception) {
                if (moved) {
                    if (Directory.Exists(root)) Directory.Move(root, root + ".incomplete-" + Guid.NewGuid().ToString("N"));
                    Directory.Move(backup, root);
                }
                Process.Start(exe);
                return 5;
            }
            try { Directory.Delete(backup, true); } catch (IOException) { }
        }
        return 0;
    }
}
