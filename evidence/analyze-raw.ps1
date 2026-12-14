param([string[]]$Path)
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Text;
public static class Spec {
    static double Goertzel(float[] x, int start, int n, double freq, int sr) {
        double k = 2.0 * Math.Cos(2.0 * Math.PI * freq / sr);
        double s1 = 0, s2 = 0;
        for (int i = 0; i < n; i++) { double s0 = x[start + i] + k * s1 - s2; s2 = s1; s1 = s0; }
        double power = s1 * s1 + s2 * s2 - k * s1 * s2;
        return Math.Sqrt(power) * 2.0 / n;
    }
    public static string Analyze(string path) {
        byte[] b = File.ReadAllBytes(path);
        int frames = b.Length / 8;
        float[] left = new float[frames];
        for (int i = 0; i < frames; i++) left[i] = BitConverter.ToSingle(b, i * 8);
        int sr = 44100;
        var sb = new StringBuilder();
        sb.AppendLine(Path.GetFileName(path));
        for (int w = 2; w <= 4; w += 2) {
            int start = w * sr;
            if (start + sr > frames) break;
            double m440 = Goertzel(left, start, sr, 440, sr);
            double m660 = Goertzel(left, start, sr, 660, sr);
            double rms = 0; for (int i = 0; i < sr; i++) rms += left[start + i] * left[start + i];
            rms = Math.Sqrt(rms / sr);
            sb.AppendLine(string.Format("  t={0}s  rms={1:G4}  440Hz={2:G4}  660Hz={3:G4}  660/440={4:F3}", w, rms, m440, m660, m660 / m440));
        }
        return sb.ToString();
    }
}
"@
foreach ($p in $Path) { [Spec]::Analyze($p) }
