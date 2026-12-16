package com.matehfields.organessonium.ciinput;

import android.app.Activity;
import android.app.Instrumentation;
import android.app.UiAutomation;
import android.os.Bundle;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.view.accessibility.AccessibilityNodeInfo;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/** Writes one value through the Android editor exercised by the Discord check. */
public final class TokenInput extends Instrumentation {
    private static final String APP = "com.matehfields.organessonium";
    private String inputPath;

    @Override
    public void onCreate(Bundle args) {
        super.onCreate(args);
        inputPath = args.getString("input_path", "");
        start();
    }

    @Override
    public void onStart() {
        Bundle result = new Bundle();
        String status;
        try {
            status = writeAndVerify(getUiAutomation());
        } catch (IOException | RuntimeException error) {
            // Never send the credential or UI hierarchy to the runner log.
            status = "editor_error";
        }
        result.putString("token_input", status);
        finish(status.equals("verified") ? Activity.RESULT_OK : Activity.RESULT_CANCELED, result);
    }

    private String writeAndVerify(UiAutomation automation) throws IOException {
        if (!inputPath.matches("/data/local/tmp/org-ci-token-[a-f0-9]{16}")) {
            return "invalid_input_path";
        }
        String token;
        try (InputStream input = new ParcelFileDescriptor.AutoCloseInputStream(
                automation.executeShellCommand("cat " + inputPath))) {
            ByteArrayOutputStream bytes = new ByteArrayOutputStream();
            byte[] chunk = new byte[161];
            int count;
            while ((count = input.read(chunk)) != -1) {
                if (bytes.size() + count > 160) return "invalid_input_length";
                bytes.write(chunk, 0, count);
            }
            token = new String(bytes.toByteArray(), StandardCharsets.US_ASCII);
        }
        if (!token.matches("[A-Za-z0-9_.-]{24,160}")) return "invalid_input";

        AccessibilityNodeInfo editor = automation.findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
        if (editor == null || !APP.contentEquals(editor.getPackageName()) ||
                !editor.isEditable() || editor.isPassword()) {
            return "expected_visible_editor";
        }

        Bundle action = new Bundle();
        action.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, token);
        if (!editor.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, action)) {
            return "set_text_rejected";
        }
        for (int attempt = 0; attempt < 20; attempt++) {
            if (editor.refresh() && editor.getText() != null && token.contentEquals(editor.getText())) {
                return "verified";
            }
            SystemClock.sleep(100);
        }
        return "text_mismatch";
    }
}
