package com.androidfinder.tablet;

import android.content.Context;
import android.view.View;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.RadioGroup;
import android.widget.TextView;

import com.google.android.material.button.MaterialButton;
import com.google.android.material.button.MaterialButtonToggleGroup;
import com.google.android.material.materialswitch.MaterialSwitch;
import com.google.android.material.radiobutton.MaterialRadioButton;
import com.google.android.material.snackbar.Snackbar;

import java.util.ArrayList;
import java.util.List;

/**
 * Binds one inflated settings_panel layout (home card or in-stream sheet) to {@link Settings}.
 * Resolution rows and refresh buttons the selected codec cannot do are disabled with a reason.
 */
final class SettingsPanel {
    static final int CHANGED_STREAM = 1;  // resolution / refresh / quality / codec: needs CONFIG
    static final int CHANGED_STATS = 2;
    static final int CHANGED_GPU = 3;
    static final int CHANGED_DIM = 4;
    static final int CHANGED_SOUND = 5;
    static final int CHANGED_INK = 6;

    interface OnChange {
        void onSettingsChanged(int what);
    }

    private final View root;
    private final Settings settings;
    private final OnChange onChange;
    private final RadioGroup resolutionGroup, codecGroup;
    private final MaterialButtonToggleGroup fpsGroup, qualityGroup, dimGroup;
    private final MaterialSwitch statsSwitch, gpuSwitch, soundSwitch, inkSwitch;
    private final TextView fpsHint, decoderHint, codecHint, gpuHint;
    private final MaterialRadioButton[] resolutionButtons;
    private final int[] fpsIds, qualityIds, dimIds;
    private final List<String> codecIds = new ArrayList<>();
    private final List<Integer> codecButtonIds = new ArrayList<>();
    private String codecSignature = "";
    private boolean binding;

    SettingsPanel(View root, Settings settings, OnChange onChange) {
        this.root = root;
        this.settings = settings;
        this.onChange = onChange;
        Context ctx = root.getContext();
        resolutionGroup = root.findViewById(R.id.resolution_group);
        codecGroup = root.findViewById(R.id.codec_group);
        codecHint = root.findViewById(R.id.codec_hint);
        fpsGroup = root.findViewById(R.id.fps_group);
        fpsHint = root.findViewById(R.id.fps_hint);
        qualityGroup = root.findViewById(R.id.quality_group);
        dimGroup = root.findViewById(R.id.dim_group);
        statsSwitch = root.findViewById(R.id.stats_switch);
        gpuSwitch = root.findViewById(R.id.gpu_switch);
        soundSwitch = root.findViewById(R.id.sound_switch);
        inkSwitch = root.findViewById(R.id.ink_switch);
        decoderHint = root.findViewById(R.id.decoder_hint);
        gpuHint = root.findViewById(R.id.gpu_hint);

        resolutionButtons = new MaterialRadioButton[settings.resolutions.size()];
        for (int i = 0; i < resolutionButtons.length; i++) {
            MaterialRadioButton b = new MaterialRadioButton(ctx);
            b.setId(View.generateViewId());
            b.setMinHeight(dp(ctx, 44));
            resolutionGroup.addView(b, new RadioGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
            resolutionButtons[i] = b;
        }
        fpsIds = new int[settings.fpsOptions.length];
        for (int i = 0; i < fpsIds.length; i++) {
            fpsIds[i] = addToggle(fpsGroup, settings.fpsOptions[i] + " Hz");
        }
        qualityIds = new int[Settings.QUALITY_IDS.length];
        for (int i = 0; i < qualityIds.length; i++) {
            qualityIds[i] = addToggle(qualityGroup, Settings.QUALITY_LABELS[i]);
        }
        dimIds = new int[IdleDim.MINUTES.length];
        for (int i = 0; i < dimIds.length; i++) {
            dimIds[i] = addToggle(dimGroup, IdleDim.label(IdleDim.MINUTES[i]));
        }

        refresh();

        resolutionGroup.setOnCheckedChangeListener((g, id) -> {
            if (binding) return;
            for (int i = 0; i < resolutionButtons.length; i++) {
                if (resolutionButtons[i].getId() != id) continue;
                Limits.Rung r = settings.resolutions.get(i);
                if (r.width == settings.width && r.height == settings.height) return;
                settings.width = r.width;
                settings.height = r.height;
                settings.sizeSaved = true;
                settings.save();
                updateLabels();
                onChange.onSettingsChanged(CHANGED_STREAM);
            }
        });
        fpsGroup.addOnButtonCheckedListener((g, id, checked) -> {
            if (binding || !checked) return;
            for (int i = 0; i < fpsIds.length; i++) {
                if (fpsIds[i] != id || settings.fps == settings.fpsOptions[i]) continue;
                settings.fps = settings.fpsOptions[i];
                settings.sizeSaved = true;
                settings.save();
                updateLabels();
                onChange.onSettingsChanged(CHANGED_STREAM);
            }
        });
        qualityGroup.addOnButtonCheckedListener((g, id, checked) -> {
            if (binding || !checked) return;
            for (int i = 0; i < qualityIds.length; i++) {
                if (qualityIds[i] != id || settings.quality.equals(Settings.QUALITY_IDS[i])) continue;
                settings.quality = Settings.QUALITY_IDS[i];
                settings.save();
                onChange.onSettingsChanged(CHANGED_STREAM);
            }
        });
        dimGroup.addOnButtonCheckedListener((g, id, checked) -> {
            if (binding || !checked) return;
            for (int i = 0; i < dimIds.length; i++) {
                if (dimIds[i] != id || settings.dimMinutes == IdleDim.MINUTES[i]) continue;
                settings.dimMinutes = IdleDim.MINUTES[i];
                settings.save();
                onChange.onSettingsChanged(CHANGED_DIM);
            }
        });
        codecGroup.setOnCheckedChangeListener((g, id) -> {
            if (binding) return;
            for (int i = 0; i < codecButtonIds.size(); i++) {
                if (codecButtonIds.get(i) != id || settings.codec.equals(codecIds.get(i))) continue;
                String moved = settings.selectCodec(codecIds.get(i));
                refresh(); // selection, labels and verdicts are per codec
                if (moved != null) showSnackbar(root, moved);
                onChange.onSettingsChanged(CHANGED_STREAM);
            }
        });
        statsSwitch.setOnCheckedChangeListener((b, checked) -> {
            if (binding || settings.showStats == checked) return;
            settings.showStats = checked;
            settings.save();
            onChange.onSettingsChanged(CHANGED_STATS);
        });
        gpuSwitch.setOnCheckedChangeListener((b, checked) -> {
            if (binding || settings.gpuSharpen == checked) return;
            settings.gpuSharpen = checked;
            settings.save();
            onChange.onSettingsChanged(CHANGED_GPU);
        });
        soundSwitch.setOnCheckedChangeListener((b, checked) -> {
            if (binding || settings.sound == checked) return;
            settings.sound = checked;
            settings.save();
            onChange.onSettingsChanged(CHANGED_SOUND);
        });
        inkSwitch.setOnCheckedChangeListener((b, checked) -> {
            if (binding || settings.inkPreview == checked) return;
            settings.inkPreview = checked;
            settings.save();
            onChange.onSettingsChanged(CHANGED_INK);
        });
    }

    /** Re-read values, decoders and verdicts without firing listeners. */
    void refresh() {
        binding = true;
        rebuildCodecs();
        int r = settings.indexOfResolution(settings.width, settings.height);
        if (r >= 0) resolutionGroup.check(resolutionButtons[r].getId());
        int f = settings.indexOfFps(settings.fps);
        if (f >= 0) fpsGroup.check(fpsIds[f]);
        int q = Settings.indexOfQuality(settings.quality);
        if (q >= 0) qualityGroup.check(qualityIds[q]);
        for (int i = 0; i < dimIds.length; i++) {
            if (IdleDim.MINUTES[i] == settings.dimMinutes) dimGroup.check(dimIds[i]);
        }
        statsSwitch.setChecked(settings.showStats);
        gpuSwitch.setChecked(settings.gpuSharpen);
        soundSwitch.setChecked(settings.sound);
        inkSwitch.setChecked(settings.inkPreview);
        for (int i = 0; i < codecIds.size(); i++) {
            if (codecIds.get(i).equals(settings.codec)) codecGroup.check(codecButtonIds.get(i));
        }
        binding = false;
        updateLabels();
    }

    /** One radio per usable codec, labelled with the measured (or, until measured, claimed) kind. */
    private void rebuildCodecs() {
        StringBuilder sig = new StringBuilder();
        for (VideoDecoder.Choice c : settings.decoders.values()) sig.append(c.codec).append(c.hardware).append(';');
        if (sig.toString().equals(codecSignature)) return;
        codecSignature = sig.toString();
        codecGroup.removeAllViews();
        codecIds.clear();
        codecButtonIds.clear();
        Context ctx = root.getContext();
        for (VideoDecoder.Choice c : settings.decoders.values()) {
            MaterialRadioButton b = new MaterialRadioButton(ctx);
            b.setId(View.generateViewId());
            b.setMinHeight(dp(ctx, 44));
            b.setText(Codecs.label(c.codec, c.hardware));
            codecGroup.addView(b, new RadioGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
            codecIds.add(c.codec);
            codecButtonIds.add(b.getId());
        }
    }

    private void updateLabels() {
        String auto = settings.autoCodecReason();
        codecHint.setText(auto);
        codecHint.setVisibility(auto == null ? View.GONE : View.VISIBLE);

        VideoDecoder.Choice d = settings.decoders.get(settings.codec);
        boolean software = d != null && !d.hardware;
        decoderHint.setVisibility(software ? View.VISIBLE : View.GONE);
        if (software) {
            decoderHint.setText(decoderHint.getContext().getString(
                    R.string.software_decoder_hint, Codecs.name(settings.codec)));
        }
        gpuHint.setText(software ? R.string.gpu_sharpen_hint : R.string.gpu_sharpen_hint_hardware);

        // Resolution rows at the selected refresh. Hard limits disable the row; otherwise a
        // capability-check verdict (measured) wins over the software-speed estimate (warning).
        for (int i = 0; i < resolutionButtons.length; i++) {
            Limits.Rung r = settings.resolutions.get(i);
            Limits.Verdict v = settings.availability(r.width, r.height, settings.fps);
            String measured = settings.verdict(r.width, r.height, settings.fps);
            String at = " at " + settings.fps + " Hz";
            String suffix;
            if (Limits.Verdict.blocks(v)) {
                suffix = "   —   " + v.reason + at;
            } else if (measured != null) {
                // Rows stay short ("may stutter"); the hint below names the bottleneck.
                suffix = "   —   " + (measured.startsWith("may stutter") ? "may stutter" : measured) + at;
            } else if (v != null) {
                suffix = "   —   may stutter" + at + " (" + v.reason + ")";
            } else {
                suffix = "";
            }
            resolutionButtons[i].setText(r.width + " × " + r.height + "   ·   " + r.note + suffix);
            resolutionButtons[i].setEnabled(!Limits.Verdict.blocks(v));
        }

        // Refresh buttons at the selected size; the hint lists verdicts, warnings and reasons.
        StringBuilder hint = new StringBuilder();
        for (int i = 0; i < settings.fpsOptions.length; i++) {
            int fps = settings.fpsOptions[i];
            Limits.Verdict v = settings.availability(settings.width, settings.height, fps);
            root.findViewById(fpsIds[i]).setEnabled(!Limits.Verdict.blocks(v));
            String measured = settings.verdict(settings.width, settings.height, fps);
            String line;
            if (Limits.Verdict.blocks(v)) line = "unavailable — " + v.reason;
            else if (measured != null) line = measured;
            else if (v != null) line = "may stutter — " + v.reason;
            else continue;
            if (hint.length() > 0) hint.append('\n');
            hint.append(fps).append(" Hz: ").append(line);
        }
        fpsHint.setText(hint.length() == 0 ? "" : "At " + settings.width + " × " + settings.height
                + " with " + Codecs.name(settings.codec) + "\n" + hint);
        fpsHint.setVisibility(hint.length() == 0 ? View.GONE : View.VISIBLE);
    }

    /** A long snackbar whose message may wrap (selection-moved explanations are long). */
    static void showSnackbar(View anchor, String text) {
        Snackbar s = Snackbar.make(anchor, text, Snackbar.LENGTH_LONG);
        TextView t = s.getView().findViewById(com.google.android.material.R.id.snackbar_text);
        if (t != null) t.setMaxLines(3);
        s.show();
    }

    private static int addToggle(MaterialButtonToggleGroup group, String text) {
        MaterialButton b = new MaterialButton(group.getContext(), null,
                com.google.android.material.R.attr.materialButtonOutlinedStyle);
        b.setId(View.generateViewId());
        b.setText(text);
        group.addView(b, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        return b.getId();
    }

    private static int dp(Context ctx, int v) {
        return Math.round(v * ctx.getResources().getDisplayMetrics().density);
    }
}
