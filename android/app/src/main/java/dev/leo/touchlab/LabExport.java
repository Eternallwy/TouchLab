package dev.leo.touchlab;

import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

/** Bounded snapshot taken before the Android document picker can pause the activity. */
final class LabExport {
    private final String text;
    private final Map<String,String> traces;

    LabExport(String text, FullscreenChecks checks) {
        this.text = text;
        traces = checks == null ? null : checks.traces();
    }

    void writeTo(OutputStream stream) throws IOException {
        if (traces == null) {
            stream.write(text.getBytes(StandardCharsets.UTF_8));
            return;
        }
        try (ZipOutputStream zip = new ZipOutputStream(stream)) {
            entry(zip, "touchlab-report.txt", text);
            for (Map.Entry<String,String> file : traces.entrySet()) entry(zip, file.getKey(), file.getValue());
        }
    }
    private static void entry(ZipOutputStream zip, String name, String body) throws IOException {
        zip.putNextEntry(new ZipEntry(name));
        zip.write(body.getBytes(StandardCharsets.UTF_8));
        zip.closeEntry();
    }
}
