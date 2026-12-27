using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

namespace AlishaLauncher
{
    static class Program
    {
        [STAThread]
        static void Main()
        {
            string baseDir = AppDomain.CurrentDomain.BaseDirectory;
            string scriptPath = Path.Combine(baseDir, "assistant.ps1");

            if (!File.Exists(scriptPath))
            {
                MessageBox.Show(
                    "Could not find assistant.ps1 next to Alisha.exe.\n\nKeep Alisha.exe inside the floating-assistant folder:\n" + baseDir,
                    "Alisha Launcher",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Error
                );
                return;
            }

            ProcessStartInfo psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + scriptPath + "\"",
                WorkingDirectory = baseDir,
                UseShellExecute = false,
                CreateNoWindow = true
            };

            try
            {
                Process.Start(psi);
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    "Failed to start Alisha:\n" + ex.Message,
                    "Alisha Launcher",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Error
                );
            }
        }
    }
}
