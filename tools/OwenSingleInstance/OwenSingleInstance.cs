// Per-user tray utility. No serial access, editor input, or process termination.
using System;
using System.IO;
using System.Drawing;
using System.Diagnostics;
using System.Collections.Generic;
using System.Threading;
using System.Runtime.InteropServices;
using System.Windows.Forms;

internal sealed class OwenSingleInstance : ApplicationContext {
#if SIMULATION
    const string Key = @"Local\OwenSingleInstance.Test.";
    static readonly string Editor = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "MockOwenEditor.exe");
#else
    const string Key = @"Local\OwenSingleInstance.";
    static readonly string Editor = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        @"Programs\Owen\Owen Logic\ProgramRelayFBD.exe");
#endif
    static readonly string Name = Path.GetFileNameWithoutExtension(Editor);
    static readonly string StatusFile = Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"status.txt");
    const string Title = "ОВЕН Логик · один экземпляр";
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] static extern IntPtr GetLastActivePopup(IntPtr hwnd);

    static List<int> Editors() {
        var result = new List<int>();
        foreach (Process p in Process.GetProcessesByName(Name)) {
            using (p) {
                try {
                    if (p.HasExited) continue;
                    string image = p.MainModule.FileName;
                    if (String.Equals(Path.GetFileName(Path.GetDirectoryName(image)), "ProjectJsonConverter",
                                      StringComparison.OrdinalIgnoreCase)) continue;
                    result.Add(p.Id);
                } catch (InvalidOperationException) {
                    if (!p.HasExited) throw;
                }
            }
        }
        return result;
    }

    static void Focus(int pid) {
        using (var p = Process.GetProcessById(pid)) {
            var h = p.MainWindowHandle;
            if (h == IntPtr.Zero) return;
            if (IsIconic(h)) ShowWindowAsync(h,9);
            var popup = GetLastActivePopup(h);
            SetForegroundWindow(popup == IntPtr.Zero ? h : popup);
        }
    }

    // One lifetime mutex per desktop session. The last owner releases the file
    // and removes its status before a new launch can acquire this mutex.
    static int RunGuard(string project) {
        using (var gate = new Mutex(false, Key+"Tray")) {
            bool acquired = false;
            for (int attempt=0; attempt<100 && !acquired; ++attempt) {
                try { acquired = gate.WaitOne(50); } catch (AbandonedMutexException) { acquired=true; }
                if (acquired) break;
                var active = Editors();
                if (active.Count > 1) return 4;
                if (active.Count == 0) continue;  // starting or closing
                try { Focus(active[0]); } catch (ArgumentException) { continue; }
                if (project != null) {
                    EventWaitHandle signal;
                    if (EventWaitHandle.TryOpenExisting(Key+"ProjectBusy",out signal))
                        using (signal) signal.Set();
                }
                return 2;
            }
            if (!acquired) return 4;
            try {
                var ids=Editors();
                if (ids.Count>1) return 4;
                Process selected;
                if (ids.Count==1) {
                    selected=Process.GetProcessById(ids[0]);
                    Focus(ids[0]);
                } else {
                    selected=Process.Start(new ProcessStartInfo(Editor) {
                        UseShellExecute=false, WorkingDirectory=Path.GetDirectoryName(Editor),
                        Arguments=project==null ? "" : "\"" + project + "\""
                    });
                }
                if (selected==null) return 4;
                using (selected) {
                    if (selected.HasExited) return 4;
                    using (var app=new OwenSingleInstance(selected,ids.Count==1 && project!=null)) {
                        Application.Run(app);
                    }
                }
                return 0;
            } finally { gate.ReleaseMutex(); }
        }
    }

    readonly NotifyIcon tray = new NotifyIcon();
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    readonly EventWaitHandle busy = new EventWaitHandle(false,EventResetMode.AutoReset,Key+"ProjectBusy");
    readonly ToolStripMenuItem label = new ToolStripMenuItem();
    FileStream image;
    EventWaitHandle marker;
    readonly Process owner;
    string last;
    int ticks;
    void Report(string state, string message, bool warn) {
        string value = state + " " + owner.Id;
        if (last == value) return;
        last = value;
        label.Text = message;
        tray.Text = message.Length > 62 ? Title : message;
        tray.Icon = warn ? SystemIcons.Warning : SystemIcons.Shield;
        try { using (var self=Process.GetCurrentProcess()) File.WriteAllText(StatusFile, value + " " + self.Id); }
        catch (IOException) {} catch (UnauthorizedAccessException) {}
        if (warn) tray.ShowBalloonTip(5000,Title,message,ToolTipIcon.Warning);
    }
    void Release() {
        if (marker != null) { marker.Reset(); marker.Dispose(); marker=null; }
        if (image != null) { image.Dispose(); image=null; }
    }
    void Check() {
        try {
            if (owner.HasExited) {
                timer.Stop();
                Release();
                ExitThread();
                return;
            }
            if (busy.WaitOne(0))
                tray.ShowBalloonTip(5500,Title,"Вторая копия заблокирована. Откройте проект через «Файл → Открыть» в редакторе.",ToolTipIcon.Info);
            if (image != null && ++ticks % 12 != 0) return;
            var ids = Editors();
            if (ids.Count != 1 || ids[0] != owner.Id) {
                Report("CONFLICT","Проверьте процессы ОВЕН Логик. Запись запрещена.",true);
                return;
            }
            if (image == null) {
                if (!String.Equals(owner.MainModule.FileName,Editor,StringComparison.OrdinalIgnoreCase)) {
                    Report("OTHER","Другая установка ОВЕН Логик. Блокировки файла нет.",true);
                    return;
                }
                // Allow the .NET host to finish reading its own image on startup.
                if ((DateTime.Now-owner.StartTime).TotalMilliseconds < 1200) {
                    Report("STARTING","ОВЕН Логик · запуск редактора",false);
                    return;
                }
                using (var candidate = new ImageLease(Editor)) {
                    marker = new EventWaitHandle(true,EventResetMode.ManualReset,Key+"Locked."+owner.Id);
                    marker.Set();
                    image = candidate.Take();
                }
            }
            Report("LOCKED","ОВЕН Логик · защищён процесс "+owner.Id,false);
        } catch (Exception ex) {
            Report("ERROR","Блокировка не подтверждена. Код "+(ex.HResult & 65535),true);
        }
    }
    sealed class ImageLease : IDisposable {
        FileStream stream;
        public ImageLease(string path) {
            stream = File.Open(path,FileMode.Open,FileAccess.Read,FileShare.None);
            try {
                try {
                    using (File.Open(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete)) {}
                } catch (IOException ex) {
                    if ((ex.HResult & 65535)==32) return;
                    throw;
                }
                throw new IOException("Sharing check failed");
            } catch { Dispose(); throw; }
        }
        public FileStream Take() { var f=stream; stream=null; return f; }
        public void Dispose() { if (stream!=null) stream.Dispose(); }
    }
    OwenSingleInstance(Process selected, bool busyProject) {
        owner=selected;
        label.Enabled=false;
        var menu = new ContextMenuStrip();
        menu.Items.Add(label);
        menu.Items.Add("Показать ОВЕН Логик",null,delegate { ShowEditor(); });
        tray.ContextMenuStrip=menu;
        tray.DoubleClick += delegate { ShowEditor(); };
        tray.Icon=SystemIcons.Shield;
        tray.Visible=true;
        if (busyProject) busy.Set();
        Report("STARTING","ОВЕН Логик · запуск редактора",false);
        timer.Interval=150;
        timer.Tick += delegate { Check(); };
        timer.Start();
    }
    protected override void Dispose(bool disposing) {
        if (disposing) {
            timer.Dispose(); Release(); busy.Dispose();
            tray.Visible=false; tray.Dispose();
            try { File.Delete(StatusFile); } catch (IOException) {} catch (UnauthorizedAccessException) {}
        }
        base.Dispose(disposing);
    }
    void ShowEditor() {
        try { if (!owner.HasExited) Focus(owner.Id); }
        catch (ArgumentException) {}
        catch (InvalidOperationException) {}
    }
    [STAThread] static int Main(string[] args) {
        try {
            string file=null;
            if (args.Length>1) return 3;
            if (args.Length==1) {
                if (!String.Equals(Path.GetExtension(args[0]),".owle",StringComparison.OrdinalIgnoreCase)
                    || !File.Exists(args[0])) return 3;
                file=Path.GetFullPath(args[0]);
            }
            Application.EnableVisualStyles();
            return RunGuard(file);
        } catch (Exception ex) {
#if SIMULATION
            Console.Error.WriteLine(ex.Message);
#else
            MessageBox.Show("Не удалось запустить защиту. "+ex.Message,Title,MessageBoxButtons.OK,MessageBoxIcon.Warning);
#endif
            return 5;
        }
    }
}
