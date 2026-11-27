using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Management;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Windows.Forms;

namespace UniversalDiskWriter
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }
    }

    internal sealed class DiskTarget
    {
        public int Index;
        public long Size;
        public string Model;
        public string PnpId;
        public string Label;
        public override string ToString() { return Label; }
    }

    internal sealed class WriteRequest
    {
        public DiskTarget Target;
        public string ImagePath;
    }

    internal sealed class MainForm : Form
    {
        private static readonly Color Background = Color.FromArgb(15, 23, 38);
        private static readonly Color Surface = Color.FromArgb(23, 35, 56);
        private static readonly Color Field = Color.FromArgb(12, 21, 36);
        private static readonly Color MainText = Color.FromArgb(240, 245, 251);
        private static readonly Color MutedText = Color.FromArgb(165, 180, 199);
        private static readonly Color Accent = Color.FromArgb(39, 193, 146);
        private readonly SplitContainer split;
        private readonly Panel nav;
        private readonly Panel page;
        private readonly Panel imageCard;
        private readonly Panel usbCard;
        private readonly Panel warningCard;
        private readonly Panel actionCard;
        private readonly TextBox imagePath;
        private readonly ComboBox diskList;
        private readonly Button writeButton;
        private readonly Button refreshButton;
        private readonly Label statusLabel;
        private readonly ProgressBar progress;
        private readonly Label warningText;
        private readonly BackgroundWorker writer;
        private readonly ToolTip tips;
        private string selectedImage = String.Empty;
        private bool busy;

        public MainForm()
        {
            Text = "Universal Disk Writer";
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(1180, 820);
            MinimumSize = new Size(1000, 760);
            BackColor = Background;
            Font = new Font("Segoe UI", 9F, FontStyle.Regular);
            AutoScaleMode = AutoScaleMode.Font;

            split = new SplitContainer();
            split.Dock = DockStyle.Fill;
            split.Orientation = Orientation.Vertical;
            split.FixedPanel = FixedPanel.Panel1;
            split.IsSplitterFixed = false;
            split.SplitterWidth = 1;
            split.BackColor = Color.FromArgb(32, 47, 66);
            Controls.Add(split);
            split.Panel1MinSize = 210;
            split.Panel2MinSize = 560;
            split.SplitterDistance = 240;

            nav = new Panel();
            nav.Dock = DockStyle.Fill;
            nav.BackColor = Color.FromArgb(12, 20, 34);
            split.Panel1.Controls.Add(nav);

            page = new Panel();
            page.Dock = DockStyle.Fill;
            page.AutoScroll = true;
            page.BackColor = Background;
            split.Panel2.Controls.Add(page);

            BuildNavigation();

            Label heading = AddLabel(page, "Bootable USB", 34, 28, 25F, MainText, true);
            Label subheading = AddLabel(page, "Create bootable media from a hybrid ISO image.", 36, 72, 10F, MutedText, false);
            AddLabel(page, "IMAGE", 34, 123, 8F, Color.FromArgb(143, 163, 187), true);

            int contentWidth = ClientSize.Width - split.SplitterDistance - split.SplitterWidth;
            imageCard = MakeCard(34, 145, contentWidth - 68, 126);
            page.Controls.Add(imageCard);
            AddLabel(imageCard, "Choose an image file", 18, 13, 12F, MainText, true);
            AddLabel(imageCard, "Select the ISO image you want written to the USB drive.", 18, 39, 8F, MutedText, false);
            imagePath = new TextBox();
            imagePath.Location = new Point(18, 73);
            imagePath.Height = 30;
            imagePath.ReadOnly = true;
            StyleTextBox(imagePath);
            imageCard.Controls.Add(imagePath);
            Button browseButton = MakeButton("Browse...", false);
            browseButton.Size = new Size(155, 34);
            browseButton.Location = new Point(imageCard.Width - 173, 71);
            imageCard.Controls.Add(browseButton);
            browseButton.Click += BrowseImage;

            AddLabel(page, "USB DRIVE", 34, 294, 8F, Color.FromArgb(143, 163, 187), true);
            usbCard = MakeCard(34, 316, contentWidth - 68, 118);
            page.Controls.Add(usbCard);
            AddLabel(usbCard, "Choose a destination drive", 18, 13, 12F, MainText, true);
            AddLabel(usbCard, "Only USB disks that are not Windows system or boot disks are listed.", 18, 39, 8F, MutedText, false);
            diskList = new ComboBox();
            diskList.Location = new Point(18, 70);
            diskList.Height = 30;
            diskList.DropDownStyle = ComboBoxStyle.DropDownList;
            diskList.FlatStyle = FlatStyle.Flat;
            diskList.BackColor = Field;
            diskList.ForeColor = Color.FromArgb(224, 233, 244);
            diskList.Font = new Font("Segoe UI", 9F);
            usbCard.Controls.Add(diskList);
            refreshButton = MakeButton("Refresh", false);
            refreshButton.Size = new Size(155, 34);
            refreshButton.Location = new Point(usbCard.Width - 173, 68);
            usbCard.Controls.Add(refreshButton);
            refreshButton.Click += delegate { RefreshDisks(); };
            diskList.SelectedIndexChanged += delegate { UpdateReady(); };

            warningCard = new Panel();
            warningCard.Location = new Point(34, 456);
            warningCard.Size = new Size(contentWidth - 68, 66);
            warningCard.BackColor = Color.FromArgb(48, 38, 24);
            page.Controls.Add(warningCard);
            Panel warningStripe = new Panel();
            warningStripe.Dock = DockStyle.Left;
            warningStripe.Width = 4;
            warningStripe.BackColor = Color.FromArgb(237, 165, 55);
            warningCard.Controls.Add(warningStripe);
            AddLabel(warningCard, "This will erase the selected USB drive", 17, 9, 9F, Color.FromArgb(255, 213, 138), true);
            warningText = AddLabel(warningCard, "Save your files first. Supports hybrid bootable images; some Windows installer ISOs need another method.", 17, 32, 8F, Color.FromArgb(216, 193, 155), false);
            warningText.AutoSize = false;
            warningText.Height = 25;
            warningText.TextAlign = ContentAlignment.MiddleLeft;

            actionCard = MakeCard(34, 546, contentWidth - 68, 154);
            page.Controls.Add(actionCard);
            statusLabel = AddLabel(actionCard, "Ready - choose an image and USB drive.", 18, 12, 9F, Color.FromArgb(178, 192, 210), false);
            progress = new ProgressBar();
            progress.Location = new Point(18, 39);
            progress.Height = 10;
            progress.Minimum = 0;
            progress.Maximum = 100;
            actionCard.Controls.Add(progress);
            AddLabel(actionCard, "Writing replaces all data on the selected disk.", 18, 66, 9F, Color.FromArgb(232, 239, 247), true);
            AddLabel(actionCard, "Click Write to review the target and confirm.", 18, 89, 8F, MutedText, false);
            writeButton = MakeButton("Write image to USB", true);
            writeButton.Size = new Size(235, 40);
            writeButton.Location = new Point(actionCard.Width - 253, 82);
            writeButton.Enabled = false;
            actionCard.Controls.Add(writeButton);
            writeButton.Click += StartWrite;

            Label footer = AddLabel(nav, "Writes directly to the selected physical disk.", 20, nav.Height - 66, 8F, Color.FromArgb(130, 147, 168), false);
            footer.Anchor = AnchorStyles.Bottom | AnchorStyles.Left;
            footer.MaximumSize = new Size(195, 45);
            footer.AutoSize = true;

            tips = new ToolTip();
            tips.SetToolTip(diskList, "Selecting a disk and writing an image erases its contents.");
            tips.SetToolTip(refreshButton, "Rescan connected USB disks.");
            tips.SetToolTip(writeButton, "Writes the selected ISO directly to the entire USB disk.");
            writer = new BackgroundWorker();
            writer.WorkerReportsProgress = true;
            writer.DoWork += WriteWorker;
            writer.ProgressChanged += WriteProgress;
            writer.RunWorkerCompleted += WriteCompleted;

            page.Resize += delegate { LayoutPage(); };
            nav.Resize += delegate { LayoutNavigationFooter(); };
            Shown += delegate { LayoutPage(); RefreshDisks(); };
        }

        private void BuildNavigation()
        {
            Panel brandMark = new Panel();
            brandMark.Location = new Point(20, 24);
            brandMark.Size = new Size(40, 40);
            brandMark.BackColor = Accent;
            nav.Controls.Add(brandMark);
            AddLabel(brandMark, "U", 11, 5, 23F, Color.FromArgb(16, 32, 51), true);
            AddLabel(nav, "Universal Disk Writer", 72, 24, 12F, MainText, true);
            AddLabel(nav, "BOOTABLE USB CREATOR", 72, 47, 7F, Color.FromArgb(145, 162, 183), true);
            AddLabel(nav, "HOME", 20, 111, 8F, Color.FromArgb(130, 147, 168), true);

            Panel selected = new Panel();
            selected.Location = new Point(12, 135);
            selected.Size = new Size(216, 42);
            selected.BackColor = Color.FromArgb(34, 54, 76);
            nav.Controls.Add(selected);
            Panel stripe = new Panel();
            stripe.Dock = DockStyle.Left;
            stripe.Width = 3;
            stripe.BackColor = Accent;
            selected.Controls.Add(stripe);
            AddLabel(selected, "Bootable USB", 16, 12, 9F, MainText, true);

            AddLabel(nav, "TOOLS", 20, 201, 8F, Color.FromArgb(130, 147, 168), true);
            AddLabel(nav, "Image writer", 28, 228, 9F, Color.FromArgb(178, 192, 210), false);
            Label note = AddLabel(nav, "Hybrid bootable ISO images", 20, 272, 8F, Color.FromArgb(130, 147, 168), false);
            note.MaximumSize = new Size(195, 40);
            note.AutoSize = true;
        }

        private void LayoutNavigationFooter()
        {
            foreach (Control control in nav.Controls)
            {
                Label label = control as Label;
                if (label != null && label.Text.StartsWith("Writes directly", StringComparison.Ordinal))
                    label.Location = new Point(20, Math.Max(120, nav.ClientSize.Height - 58));
            }
        }

        private void LayoutPage()
        {
            if (page == null || imageCard == null || page.ClientSize.Width < 300) return;
            int width = page.ClientSize.Width - 68;
            imageCard.Width = width;
            usbCard.Width = width;
            warningCard.Width = width;
            actionCard.Width = width;
            imagePath.Width = Math.Max(180, width - 203);
            imageCard.Controls[imageCard.Controls.Count - 1].Left = width - 173;
            diskList.Width = Math.Max(180, width - 203);
            refreshButton.Left = width - 173;
            warningText.Size = new Size(Math.Max(200, width - 48), 26);
            progress.Width = Math.Max(160, width - 36);
            writeButton.Left = width - 253;
        }

        private static Panel MakeCard(int x, int y, int width, int height)
        {
            return new Panel { Location = new Point(x, y), Size = new Size(width, height), BackColor = Surface };
        }

        private static Label AddLabel(Control parent, string text, int x, int y, float size, Color color, bool bold)
        {
            Label label = new Label();
            label.Text = text;
            label.Location = new Point(x, y);
            label.AutoSize = true;
            label.ForeColor = color;
            label.BackColor = Color.Transparent;
            label.Font = new Font("Segoe UI", size, bold ? FontStyle.Bold : FontStyle.Regular);
            parent.Controls.Add(label);
            return label;
        }

        private static Button MakeButton(string text, bool primary)
        {
            Button button = new Button();
            button.Text = text;
            button.FlatStyle = FlatStyle.Flat;
            button.FlatAppearance.BorderSize = 0;
            button.BackColor = primary ? Color.FromArgb(19, 142, 107) : Color.FromArgb(41, 59, 83);
            button.ForeColor = primary ? Color.White : Color.FromArgb(225, 234, 245);
            button.Font = new Font("Segoe UI Semibold", 9F);
            button.Cursor = Cursors.Hand;
            return button;
        }

        private static void StyleTextBox(TextBox box)
        {
            box.BackColor = Field;
            box.ForeColor = Color.FromArgb(224, 233, 244);
            box.BorderStyle = BorderStyle.FixedSingle;
            box.Font = new Font("Segoe UI", 9F);
        }

        private void BrowseImage(object sender, EventArgs e)
        {
            using (OpenFileDialog dialog = new OpenFileDialog())
            {
                dialog.Title = "Choose a bootable ISO image";
                dialog.Filter = "ISO images (*.iso)|*.iso|All files (*.*)|*.*";
                dialog.CheckFileExists = true;
                if (dialog.ShowDialog(this) == DialogResult.OK)
                {
                    selectedImage = dialog.FileName;
                    imagePath.Text = selectedImage;
                    FileInfo info = new FileInfo(selectedImage);
                    statusLabel.Text = String.Format("Selected image - {0:0.##} GB", info.Length / 1073741824.0);
                    UpdateReady();
                }
            }
        }

        private void RefreshDisks()
        {
            if (busy) return;
            string prior = (diskList.SelectedItem as DiskTarget) == null ? null : ((DiskTarget)diskList.SelectedItem).PnpId;
            diskList.Items.Clear();
            refreshButton.Enabled = false;
            statusLabel.Text = "Scanning connected USB disks...";
            try
            {
                HashSet<int> protectedDisks = GetProtectedDiskIndexes();
                List<DiskTarget> found = new List<DiskTarget>();
                using (ManagementObjectSearcher searcher = new ManagementObjectSearcher("SELECT Index, Model, Size, PNPDeviceID, InterfaceType FROM Win32_DiskDrive WHERE InterfaceType='USB'"))
                using (ManagementObjectCollection disks = searcher.Get())
                {
                    foreach (ManagementObject disk in disks)
                    {
                        int index = Convert.ToInt32(disk["Index"]);
                        if (protectedDisks.Contains(index)) continue;
                        long size = Convert.ToInt64(disk["Size"]);
                        string model = Convert.ToString(disk["Model"]).Trim();
                        string pnp = Convert.ToString(disk["PNPDeviceID"]);
                        if (String.IsNullOrEmpty(pnp) || size <= 0) continue;
                        found.Add(new DiskTarget { Index = index, Size = size, Model = model, PnpId = pnp,
                            Label = String.Format("Disk {0}  |  {1:0.#} GB  |  {2}", index, size / 1073741824.0, model) });
                    }
                }
                found.Sort(delegate(DiskTarget a, DiskTarget b) { return a.Index.CompareTo(b.Index); });
                foreach (DiskTarget disk in found) diskList.Items.Add(disk);
                if (diskList.Items.Count > 0)
                {
                    int match = 0;
                    if (prior != null)
                        for (int i = 0; i < diskList.Items.Count; i++)
                            if (((DiskTarget)diskList.Items[i]).PnpId == prior) { match = i; break; }
                    diskList.SelectedIndex = match;
                    statusLabel.Text = "USB drive list updated.";
                }
                else statusLabel.Text = "No eligible USB disk found. Connect one and refresh.";
            }
            catch (Exception ex)
            {
                diskList.Items.Clear();
                statusLabel.Text = "Could not safely check disks.";
                MessageBox.Show(this, "Universal Disk Writer could not verify system and boot disks, so writing is disabled.\r\n\r\n" + ex.Message,
                    "Disk scan failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            finally
            {
                refreshButton.Enabled = true;
                UpdateReady();
            }
        }

        private void UpdateReady()
        {
            writeButton.Enabled = !busy && !String.IsNullOrEmpty(selectedImage) && File.Exists(selectedImage) && diskList.SelectedItem != null;
        }

        private void StartWrite(object sender, EventArgs e)
        {
            DiskTarget target = diskList.SelectedItem as DiskTarget;
            if (target == null || String.IsNullOrEmpty(selectedImage)) return;
            string message = String.Format("Everything on this disk will be erased:\r\n\r\n{0}\r\n\r\nContinue?", target.Label);
            if (MessageBox.Show(this, message, "Confirm USB erase", MessageBoxButtons.YesNo, MessageBoxIcon.Warning) != DialogResult.Yes) return;

            busy = true;
            UpdateReady();
            refreshButton.Enabled = false;
            diskList.Enabled = false;
            progress.Style = ProgressBarStyle.Marquee;
            statusLabel.Text = "Checking the image and USB disk...";
            writer.RunWorkerAsync(new WriteRequest { Target = target, ImagePath = selectedImage });
        }

        private void WriteWorker(object sender, DoWorkEventArgs e)
        {
            BackgroundWorker worker = (BackgroundWorker)sender;
            WriteRequest request = (WriteRequest)e.Argument;
            worker.ReportProgress(0, "MARQUEE|Validating the image file...");

            using (FileStream source = new FileStream(request.ImagePath, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                if (source.Length <= 0) throw new InvalidDataException("The selected image file is empty.");
                if (source.Length > request.Target.Size) throw new InvalidDataException("The image is larger than the selected USB disk.");

                // Read the entire file before touching the USB disk; this catches inaccessible or truncated files.
                byte[] expectedHash;
                using (SHA256 hash = SHA256.Create()) expectedHash = hash.ComputeHash(source);
                source.Position = 0;
                worker.ReportProgress(0, "MARQUEE|Verifying the selected USB disk...");
                ValidateTarget(request.Target);

                string physicalPath = String.Format("\\\\.\\PhysicalDrive{0}", request.Target.Index);
                using (SafeFileHandle handle = Native.CreateFile(physicalPath, Native.GenericRead | Native.GenericWrite,
                    Native.FileShareRead | Native.FileShareWrite, IntPtr.Zero, Native.OpenExisting, Native.FileFlagWriteThrough, IntPtr.Zero))
                {
                    if (handle.IsInvalid) throw new IOException("Could not open the USB disk for writing. Windows error " + Marshal.GetLastWin32Error() + ".");
                    ValidateTarget(request.Target);
                    worker.ReportProgress(0, "MARQUEE|Preparing the USB disk...");
                    CleanDisk(request.Target.Index);
                    ValidateTarget(request.Target);
                    if (HasPartitions(request.Target.Index)) throw new IOException("Windows did not clear the USB partition table; no image was written.");

                    using (FileStream destination = new FileStream(handle, FileAccess.ReadWrite, 1048576, false))
                    {
                        byte[] buffer = new byte[1048576];
                        long total = source.Length;
                        long written = 0;
                        int read;
                        while ((read = source.Read(buffer, 0, buffer.Length)) > 0)
                        {
                            destination.Write(buffer, 0, read);
                            written += read;
                            worker.ReportProgress((int)(written * 100 / total), String.Format("Writing image... {0}%", (int)(written * 100 / total)));
                        }
                        destination.Flush(true);

                        worker.ReportProgress(0, "MARQUEE|Reading back the USB to verify the write...");
                        destination.Position = 0;
                        byte[] actualHash;
                        using (SHA256 verify = SHA256.Create())
                        {
                            long remaining = total;
                            while (remaining > 0)
                            {
                                int count = (int)Math.Min(buffer.Length, remaining);
                                int verifyRead = destination.Read(buffer, 0, count);
                                if (verifyRead <= 0) throw new IOException("The USB stopped returning data during verification.");
                                verify.TransformBlock(buffer, 0, verifyRead, buffer, 0);
                                remaining -= verifyRead;
                            }
                            verify.TransformFinalBlock(new byte[0], 0, 0);
                            actualHash = verify.Hash;
                        }
                        if (!HashesEqual(expectedHash, actualHash))
                            throw new IOException("Read-back verification failed. The USB data does not match the selected image.");
                        worker.ReportProgress(100, "Write completed and verified.");
                    }
                }
            }
        }

        private void WriteProgress(object sender, ProgressChangedEventArgs e)
        {
            string message = Convert.ToString(e.UserState);
            if (message.StartsWith("MARQUEE|", StringComparison.Ordinal))
            {
                progress.Style = ProgressBarStyle.Marquee;
                statusLabel.Text = message.Substring(8);
            }
            else
            {
                progress.Style = ProgressBarStyle.Continuous;
                progress.Value = Math.Max(0, Math.Min(100, e.ProgressPercentage));
                statusLabel.Text = message;
            }
        }

        private void WriteCompleted(object sender, RunWorkerCompletedEventArgs e)
        {
            busy = false;
            progress.Style = ProgressBarStyle.Continuous;
            if (e.Error == null)
            {
                progress.Value = 100;
                statusLabel.Text = "Image written and verified. You can safely remove the USB disk.";
                MessageBox.Show(this, "The image was written and verified successfully. You can now safely remove the USB disk.",
                    "Universal Disk Writer", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
            else
            {
                statusLabel.Text = "Write stopped: " + e.Error.GetBaseException().Message;
                MessageBox.Show(this, statusLabel.Text, "Universal Disk Writer - write failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            refreshButton.Enabled = true;
            diskList.Enabled = true;
            UpdateReady();
        }

        private static void ValidateTarget(DiskTarget expected)
        {
            DiskTarget actual = null;
            using (ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                "SELECT Index, Size, PNPDeviceID, InterfaceType FROM Win32_DiskDrive WHERE Index=" + expected.Index))
            using (ManagementObjectCollection disks = searcher.Get())
            {
                foreach (ManagementObject disk in disks)
                {
                    actual = new DiskTarget { Index = Convert.ToInt32(disk["Index"]), Size = Convert.ToInt64(disk["Size"]),
                        PnpId = Convert.ToString(disk["PNPDeviceID"]) };
                    if (!String.Equals(Convert.ToString(disk["InterfaceType"]), "USB", StringComparison.OrdinalIgnoreCase))
                        throw new IOException("The selected disk is no longer reported as USB.");
                }
            }
            if (actual == null || actual.Size != expected.Size || !String.Equals(actual.PnpId, expected.PnpId, StringComparison.OrdinalIgnoreCase))
                throw new IOException("The selected USB disk changed. Refresh the list and select the intended disk again.");
            if (GetProtectedDiskIndexes().Contains(expected.Index))
                throw new IOException("The selected disk is a Windows system or boot disk and cannot be written.");
        }

        private static bool HashesEqual(byte[] first, byte[] second)
        {
            if (first == null || second == null || first.Length != second.Length) return false;
            int difference = 0;
            for (int i = 0; i < first.Length; i++) difference |= first[i] ^ second[i];
            return difference == 0;
        }

        private static HashSet<int> GetProtectedDiskIndexes()
        {
            HashSet<int> result = new HashSet<int>();
            string systemDrive = (Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.System)) ?? "").TrimEnd('\\');
            using (ManagementObjectSearcher searcher = new ManagementObjectSearcher("SELECT DeviceID, DriveLetter, BootVolume, SystemVolume FROM Win32_Volume"))
            using (ManagementObjectCollection volumes = searcher.Get())
            {
                foreach (ManagementObject volume in volumes)
                {
                    string letter = Convert.ToString(volume["DriveLetter"]);
                    bool isBoot = volume["BootVolume"] != null && Convert.ToBoolean(volume["BootVolume"]);
                    bool isSystem = volume["SystemVolume"] != null && Convert.ToBoolean(volume["SystemVolume"]);
                    if (!isBoot && !isSystem && !String.Equals(letter, systemDrive, StringComparison.OrdinalIgnoreCase)) continue;
                    string device = Convert.ToString(volume["DeviceID"]);
                    if (String.IsNullOrEmpty(device)) continue;
                    foreach (int index in GetVolumeDiskExtents(device)) result.Add(index);
                }
            }
            return result;
        }

        private static IEnumerable<int> GetVolumeDiskExtents(string volumePath)
        {
            string path = volumePath.TrimEnd('\\');
            using (SafeFileHandle handle = Native.CreateFile(path, Native.GenericRead, Native.FileShareRead | Native.FileShareWrite,
                IntPtr.Zero, Native.OpenExisting, 0, IntPtr.Zero))
            {
                if (handle.IsInvalid) throw new IOException("Could not verify the Windows boot volume. Disk writing is disabled.");
                byte[] output = new byte[4096];
                uint returned;
                if (!Native.DeviceIoControl(handle, Native.IoctlVolumeGetDiskExtents, IntPtr.Zero, 0, output, (uint)output.Length, out returned, IntPtr.Zero))
                    throw new IOException("Could not map the Windows boot volume to its physical disk. Disk writing is disabled.");
                int count = BitConverter.ToInt32(output, 0);
                for (int i = 0; i < count; i++)
                {
                    int offset = 8 + i * 24;
                    if (offset + 4 > returned) throw new IOException("Windows returned invalid disk extent data.");
                    yield return BitConverter.ToInt32(output, offset);
                }
            }
        }

        private static void CleanDisk(int diskIndex)
        {
            string script = Path.Combine(Path.GetTempPath(), "UniversalDiskWriter-" + Guid.NewGuid().ToString("N") + ".txt");
            try
            {
                File.WriteAllText(script, "select disk " + diskIndex + "\r\nclean\r\nexit\r\n");
                ProcessStartInfo info = new ProcessStartInfo();
                info.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "diskpart.exe");
                info.Arguments = "/s \"" + script + "\"";
                info.UseShellExecute = false;
                info.CreateNoWindow = true;
                info.WindowStyle = ProcessWindowStyle.Hidden;
                info.RedirectStandardOutput = true;
                info.RedirectStandardError = true;
                using (Process process = Process.Start(info))
                {
                    string output = process.StandardOutput.ReadToEnd();
                    string error = process.StandardError.ReadToEnd();
                    process.WaitForExit();
                    if (process.ExitCode != 0) throw new IOException("Windows could not prepare the USB disk. " + error + " " + output);
                }
                for (int attempt = 0; attempt < 6 && HasPartitions(diskIndex); attempt++) System.Threading.Thread.Sleep(300);
            }
            finally { try { File.Delete(script); } catch { } }
        }

        private static bool HasPartitions(int diskIndex)
        {
            using (ManagementObjectSearcher searcher = new ManagementObjectSearcher("SELECT DeviceID FROM Win32_DiskPartition WHERE DiskIndex=" + diskIndex))
            using (ManagementObjectCollection parts = searcher.Get())
            {
                foreach (ManagementObject ignored in parts) return true;
            }
            return false;
        }
    }

    internal static class Native
    {
        public const uint GenericRead = 0x80000000;
        public const uint GenericWrite = 0x40000000;
        public const uint FileShareRead = 0x00000001;
        public const uint FileShareWrite = 0x00000002;
        public const uint OpenExisting = 3;
        public const uint FileFlagWriteThrough = 0x80000000;
        public const uint IoctlVolumeGetDiskExtents = 0x00560000;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input, uint inputSize,
            [Out] byte[] output, uint outputSize, out uint returned, IntPtr overlapped);
    }
}
