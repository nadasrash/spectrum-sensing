function gui = SpectrumAnalyzerGUI(fc_hz, fs_hz, gain_db, ...
        content, protocol, content_tag, on_class, gain_list, total_s, live_mode)
% SpectrumAnalyzerGUI  Live dashboard for spectrum sensing + (optional) ML.
%
%   gui = SpectrumAnalyzerGUI(fc, fs, gain, content, protocol, content_tag, ...
%                             on_class, gain_list, total_s)
%       Sweep-capture dashboard.
%
%   gui = SpectrumAnalyzerGUI(..., true)
%       LIVE MODE — shows TWO comparison panels in the right column:
%         * ML CLASSIFIER:  binary P(Empty), P(Target)
%         * ENERGY DETECTOR: binary P(Not Detected), P(Detected)
%       The ED is the textbook spectrum-sensing baseline. At low SNR it
%       fluctuates / fails; the ML stays confident. This is the thesis
%       headline result rendered live.
%
%   Public API:
%       gui.updatePSD(iq_frame)
%       gui.updateClassifierProbs(p)   1x2 [E T] or 1x3 [E I T]
%       gui.updateEDProbs(p_detected)  scalar in [0,1]   (LIVE MODE only)
%       gui.setStatus(text, color)
%       gui.setCurrentGain(g, k, n)
%       gui.addGainResult(g, snr, p)
%       gui.setSweepStart(t)
%       gui.updateNoiseFLoor(nf)
%       gui.finalizeSweep(ok, ...)
%       gui.shouldExit()
%       gui.isOpen()
if nargin < 10, live_mode = false; end
% Color palette
    C.bg        = [0.05 0.07 0.11];
    C.panel     = [0.08 0.11 0.17];
    C.border    = [0.14 0.20 0.30];
    C.cyan      = [0.00 0.87 0.94];
    C.amber     = [1.00 0.75 0.00];
    C.green     = [0.18 0.90 0.44];
    C.red       = [1.00 0.28 0.28];
    C.orange    = [1.00 0.55 0.10];
    C.textHi    = [0.95 0.97 1.00];
    C.textMid   = [0.55 0.68 0.80];
    C.gridLine  = [0.14 0.20 0.30];
% Per-class colors
    class_colors_bright = [
        0.60 0.70 0.80;     % Empty   — soft gray
        0.00 0.87 0.94 ];   % Target  — cyan
    class_names = {'EMPTY', 'TARGET'};
% ED colors
    ed_colors_bright = [
        0.60 0.70 0.80;     % Not detected — soft gray
        1.00 0.55 0.10 ];   % Detected     — orange (different from cyan
%                                                     so the two panels are
%                                                     visually distinct)
    ed_names = {'NO SIGNAL', 'SIGNAL'};
    n_classes = 2;
    n_stages = length(gain_list);
% Figure
    title_suffix = '';
if live_mode, title_suffix = '  [ LIVE — ML vs ED ]'; end
    hFig = figure( ...
'Name',           ['AI Spectrum Analyzer — CIE 599 Team 13', title_suffix], ...
'NumberTitle',    'off', ...
'Color',          C.bg, ...
'Position',       [30 30 1380 820], ...
'Resize',         'on', ...
'CloseRequestFcn', @(~,~) on_close());
% Title bar
    uicontrol(hFig, 'Style','text', ...
'Units','normalized', 'Position',[0 0.955 1 0.045], ...
'BackgroundColor',[0.03 0.05 0.09], 'ForegroundColor',C.cyan, ...
'FontName','Courier New', 'FontSize',13, 'FontWeight','bold', ...
'HorizontalAlignment','left', ...
'String',sprintf('  AI-ENABLED SPECTRUM ANALYZER   |   %.4f GHz   |   %.0f Msps   |   RX GAIN %d dB   |   %s / %s%s', ...
            fc_hz/1e9, fs_hz/1e6, gain_db, upper(content), upper(protocol), title_suffix));
% CLASS badge (sweep only)
if ~live_mode
        cc = {C.textMid, C.orange, C.cyan};
        cl = {'CLASS 0  EMPTY', 'CLASS 1  INTERFERER', 'CLASS 2  TARGET'};
        uicontrol(hFig, 'Style','text', ...
'Units','normalized', 'Position',[0.72 0.957 0.27 0.038], ...
'BackgroundColor',[0.03 0.05 0.09], 'ForegroundColor',cc{on_class+1}, ...
'FontName','Courier New', 'FontSize',11, 'FontWeight','bold', ...
'HorizontalAlignment','right', ...
'String',sprintf('%s  |  TAG: %s  ', cl{on_class+1}, content_tag));
end
% Status + progress bar (bottom)
    hStatus = uicontrol(hFig, 'Style','text', ...
'Units','normalized', 'Position',[0 0 1 0.032], ...
'BackgroundColor',[0.03 0.05 0.09], 'ForegroundColor',C.cyan, ...
'FontName','Courier New', 'FontSize',10, ...
'HorizontalAlignment','left', 'String','  Initialising hardware...');
    uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[0 0.032 1 0.014], 'BackgroundColor',C.border, 'String','');
    hProgFill = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[0 0.032 0.001 0.014], 'BackgroundColor',C.cyan, 'String','');
    hProgLabel = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[0 0.032 1 0.014], 'BackgroundColor',C.border, ...
'ForegroundColor',C.textHi, 'FontName','Courier New', ...
'FontSize',8, 'FontWeight','bold', 'HorizontalAlignment','center', ...
'String','0 %');
% Layout
    left_w  = 0.62;
    right_x = 0.64;
    right_w = 0.35;
    top_y   = 0.065;
    total_h = 0.88;
% PSD axes
    psd_h = 0.41;
    ax_psd = axes(hFig, 'Units','normalized', ...
'Position',[0.03 top_y+total_h-psd_h left_w-0.04 psd_h-0.02], ...
'Color',C.panel, 'XColor',C.textMid, 'YColor',C.textMid, ...
'GridColor',C.gridLine, 'GridAlpha',0.4, 'XGrid','on', 'YGrid','on', ...
'FontName','Courier New', 'FontSize',9, 'Box','on', 'BoxStyle','full');
    hold(ax_psd, 'on');
    freqs_mhz = linspace((fc_hz - fs_hz/2)/1e6, (fc_hz + fs_hz/2)/1e6, 1024);
    hPsdNF   = plot(ax_psd, freqs_mhz, nan(1,1024), '--', ...
'Color',C.textMid * 0.7, 'LineWidth',0.8);
    hPsdLine = plot(ax_psd, freqs_mhz, nan(1,1024), '-', ...
'Color',C.cyan, 'LineWidth',1.2);
    hPsdPeak = plot(ax_psd, freqs_mhz, nan(1,1024), '-', ...
'Color',[0.80 0.60 0.00], 'LineWidth',0.8);
    xlabel(ax_psd, 'Frequency (MHz)', 'FontName','Courier New', 'Color',C.textMid);
    ylabel(ax_psd, 'PSD (dB/Hz)', 'FontName','Courier New', 'Color',C.textMid);
    title(ax_psd,  'Real-Time PSD', 'FontName','Courier New', 'Color',C.textHi, ...
'FontSize',11, 'FontWeight','bold');
    xlim(ax_psd, [freqs_mhz(1) freqs_mhz(end)]);
    ylim(ax_psd, [-160 -60]);
    legend(ax_psd, {'Noise floor', 'Live PSD', 'Peak hold'}, ...
'TextColor', C.textMid, 'Color', C.panel, ...
'Location', 'northwest', 'FontName','Courier New', 'FontSize',8);
% Spectrogram
    spec_h = 0.30;
    ax_spec = axes(hFig, 'Units','normalized', ...
'Position',[0.03 top_y+0.06 left_w-0.04 spec_h-0.01], ...
'Color',C.bg, 'XColor',C.textMid, 'YColor',C.textMid, ...
'FontName','Courier New', 'FontSize',9, 'Box','on', ...
'BoxStyle','full', 'YDir','normal');
    SPEC_ROWS = 80;
    spec_buf  = -140 * ones(SPEC_ROWS, 1024);
    hSpecImg  = imagesc(ax_spec, freqs_mhz, 1:SPEC_ROWS, spec_buf);
    colormap(ax_spec, custom_colormap(C));
    caxis(ax_spec, [-140 -60]);
    xlabel(ax_spec, 'Frequency (MHz)', 'FontName','Courier New', 'Color',C.textMid);
    ylabel(ax_spec, 'Time (frames, newest at top)', 'FontName','Courier New', 'Color',C.textMid);
    title(ax_spec,  'Spectrogram', 'FontName','Courier New', 'Color',C.textHi, ...
'FontSize',11, 'FontWeight','bold');
    cb = colorbar(ax_spec);
    cb.Color = C.textMid; cb.Label.String = 'dBm/Hz';
    cb.Label.Color = C.textMid; cb.Label.FontName = 'Courier New';
% KPI tiles
    tile_y  = top_y + total_h - 0.13;
    tile_h  = 0.10;
    tile_w  = right_w / 4 - 0.005;
    kpi_labels = {'PEAK PSD', 'MEAN PWR', 'EST SNR', 'WINDOWS'};
    kpi_units  = {'dBm/Hz',   'dBm',      'dB',      'count'};
    hKpiVal = gobjects(4,1);
for ti = 1:4
        tx0 = right_x + (ti-1) * (tile_w + 0.006);
        panel_box(hFig, tx0, tile_y, tile_w, tile_h, C);
        uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[tx0+0.003 tile_y+tile_h-0.026 tile_w-0.006 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',7, 'FontWeight','bold', ...
'String', kpi_labels{ti});
        hKpiVal(ti) = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[tx0+0.002 tile_y+0.032 tile_w-0.004 0.040], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.cyan, ...
'FontName','Courier New', 'FontSize',14, 'FontWeight','bold', ...
'String', '--');
        uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[tx0+0.002 tile_y+0.008 tile_w-0.004 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',7, ...
'String', kpi_units{ti});
end
% Middle-right panels: ML classifier (top) + ED (bottom)
    hGainBar = []; hGainLine = []; ax_gain = [];
    hClassLabel = []; hClassBg = []; hClassFill = []; hClassVal = [];
    hEDLabel = []; hEDBg = []; hEDFill = []; hEDVal = [];
if live_mode
% TWO STACKED PANELS in the area that previously held the gain chart
        block_y = tile_y - 0.40;            % bottom of the combined block
        block_h = 0.37;                     % combined height for both panels
        gap_between = 0.01;
        sub_h = (block_h - gap_between) / 2;
% TOP: ML CLASSIFIER PANEL
        ml_y = block_y + sub_h + gap_between;
        ml_h = sub_h;
        panel_box(hFig, right_x, ml_y, right_w-0.01, ml_h, C);
        uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+0.005 ml_y+ml_h-0.024 right_w-0.02 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.cyan, ...
'FontName','Courier New', 'FontSize',10, 'FontWeight','bold', ...
'HorizontalAlignment','left', 'String','  ML CLASSIFIER');
        [hClassLabel, hClassBg, hClassFill, hClassVal] = ...
            build_prob_bars(hFig, right_x, ml_y, ml_h, right_w-0.01, ...
                            n_classes, class_names, class_colors_bright, C);
% BOTTOM: ENERGY DETECTOR PANEL
        ed_y = block_y;
        ed_h = sub_h;
        panel_box(hFig, right_x, ed_y, right_w-0.01, ed_h, C);
        uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+0.005 ed_y+ed_h-0.024 right_w-0.02 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.orange, ...
'FontName','Courier New', 'FontSize',10, 'FontWeight','bold', ...
'HorizontalAlignment','left', 'String','  ENERGY DETECTOR (BASELINE)');
        [hEDLabel, hEDBg, hEDFill, hEDVal] = ...
            build_prob_bars(hFig, right_x, ed_y, ed_h, right_w-0.01, ...
                            n_classes, ed_names, ed_colors_bright, C);
% Use the block_y as the anchor for the next panel
        mid_y = block_y;
        mid_h = block_h;
else
% GAIN SWEEP CHART (sweep mode original)
        mid_y = tile_y - 0.25;
        mid_h = 0.22;
        ax_gain = axes(hFig, 'Units','normalized', ...
'Position',[right_x mid_y right_w-0.01 mid_h], ...
'Color',C.panel, 'XColor',C.textMid, 'YColor',C.textMid, ...
'GridColor',C.gridLine, 'GridAlpha',0.5, 'YGrid','on', ...
'FontName','Courier New', 'FontSize',8, 'Box','on');
        hold(ax_gain, 'on');
        hGainBar  = bar(ax_gain, gain_list, zeros(1,n_stages), 0.6, ...
'FaceColor',C.border, 'EdgeColor','none');
        hGainLine = plot(ax_gain, gain_list, nan(1,n_stages), 'o-', ...
'Color',C.cyan, 'LineWidth',1.5, 'MarkerSize',5, ...
'MarkerFaceColor',C.cyan);
        xlabel(ax_gain, 'TX Gain (dB)', 'FontName','Courier New', 'Color',C.textMid);
        ylabel(ax_gain, 'Estimated SNR (dB)', 'FontName','Courier New', 'Color',C.textMid);
        title(ax_gain,  'SNR vs TX Gain', 'FontName','Courier New', ...
'Color',C.textHi, 'FontSize',10, 'FontWeight','bold');
        xlim(ax_gain, [min(gain_list)-5, max(gain_list)+5]);
        ylim(ax_gain, [-10 40]);
end
% Session info panel
    info_y = mid_y - 0.13;
    info_h = 0.11;
    panel_box(hFig, right_x, info_y, right_w-0.01, info_h, C);
    uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+0.005 info_y+info_h-0.024 right_w-0.02 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.cyan, ...
'FontName','Courier New', 'FontSize',9, 'FontWeight','bold', ...
'HorizontalAlignment','left', 'String','  SESSION INFO');
    info_lines = {
        sprintf('  Fc: %.4f GHz  Fs: %.0f Msps', fc_hz/1e9, fs_hz/1e6), ...
        sprintf('  RX gain: %d dB  Content: %s', gain_db, upper(content)), ...
        sprintf('  Protocol: %s  Tag: %s', upper(protocol), content_tag) };
if ~live_mode
        info_lines{end+1} = sprintf('  ON class: %d  Stages: %d  Dur: %.0f s', ...
                                    on_class, n_stages, total_s);
else
        info_lines{end+1} = '  Mode: LIVE   Comparing ML vs ED';
end
    uicontrol(hFig, 'Style','listbox', 'Units','normalized', ...
'Position',[right_x+0.004 info_y+0.005 right_w-0.015 info_h-0.030], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',8, ...
'String', info_lines, 'Value', 1, 'Enable','inactive');
% Timer panel + STOP button
    timer_y = info_y - 0.06;
    panel_box(hFig, right_x, timer_y, right_w-0.01, 0.055, C);
    uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+0.005 timer_y+0.028 right_w*0.5-0.01 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',7, 'String','ELAPSED');
    hTimerVal = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+0.005 timer_y+0.004 right_w*0.5-0.01 0.026], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.amber, ...
'FontName','Courier New', 'FontSize',15, 'FontWeight','bold', ...
'String','00:00');
    hStopBtn = [];
if live_mode
        hStopBtn = uicontrol(hFig, 'Style','pushbutton', 'Units','normalized', ...
'Position',[right_x+right_w*0.5 timer_y+0.005 right_w*0.5-0.015 0.045], ...
'BackgroundColor',C.red, 'ForegroundColor',C.textHi, ...
'FontName','Courier New', 'FontSize',12, 'FontWeight','bold', ...
'String','STOP', 'Callback', @(~,~) on_stop());
        hRemainVal = [];
else
        uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+right_w*0.5 timer_y+0.028 right_w*0.5-0.015 0.022], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',7, 'String','REMAINING');
        hRemainVal = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[right_x+right_w*0.5 timer_y+0.004 right_w*0.5-0.015 0.026], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',15, 'FontWeight','bold', ...
'String','--:--');
end
% State
    spec_row    = 1;
    psd_peak    = -160 * ones(1, 1024);
    nf_lin      = NaN;
    t_start     = [];
    snr_results = nan(1, n_stages);
    win_count   = 0;
    stop_flag   = false;
    drawnow;
% Public API
    gui.updatePSD        = @update_psd;
    gui.setStatus        = @set_status;
    gui.setCurrentGain   = @set_current_gain;
    gui.addGainResult    = @add_gain_result;
    gui.setSweepStart    = @set_sweep_start;
    gui.updateNoiseFLoor = @update_nf;
    gui.finalizeSweep    = @finalize_sweep;
    gui.isOpen           = @() ishandle(hFig);
    gui.shouldExit       = @() stop_flag || ~ishandle(hFig);
if live_mode
        gui.updateClassifierProbs = @update_classifier_probs;
        gui.updateEDProbs         = @update_ed_probs;
end
% Nested functions
function on_close()
        stop_flag = true;
try, delete(hFig); catch, end
end
function on_stop()
        stop_flag = true;
try, set(hStopBtn, 'String','STOPPING...', 'Enable','off'); catch, end
end
function update_psd(iq_frame)
if ~ishandle(hFig), return; end
        win   = hann(length(iq_frame));
        X     = fftshift(fft(double(iq_frame) .* win));
        Pxx   = (abs(X).^2) / (sum(win.^2) * fs_hz);
        Pxx_db = 10*log10(max(Pxx, 1e-30) + 1e-30);
if length(Pxx_db) ~= 1024
            Pxx_db_plot = interp1(linspace(0,1,length(Pxx_db)), Pxx_db, ...
                                  linspace(0,1,1024), 'linear', 'extrap');
else
            Pxx_db_plot = Pxx_db;
end
        psd_peak = max(psd_peak, Pxx_db_plot);
        set(hPsdLine, 'YData', Pxx_db_plot);
        set(hPsdPeak, 'YData', psd_peak);
if ~isnan(nf_lin)
            nf_db_per_hz = 10*log10(max(nf_lin/fs_hz, 1e-30));
            set(hPsdNF, 'YData', nf_db_per_hz * ones(1,1024));
end
        spec_buf = circshift(spec_buf, 1, 1);
        spec_buf(1,:) = Pxx_db_plot;
        set(hSpecImg, 'CData', spec_buf);
        win_count = win_count + 1;
        set(hKpiVal(1), 'String', sprintf('%.1f', max(Pxx_db_plot)));
        mean_pwr_db = 10*log10(max(mean(Pxx) * fs_hz, 1e-30));
        set(hKpiVal(2), 'String', sprintf('%.1f', mean_pwr_db));
if ~isnan(nf_lin)
            snr_db = 10*log10(max(mean(Pxx)*fs_hz - nf_lin, eps) / max(nf_lin, eps));
            set(hKpiVal(3), 'String', sprintf('%+.1f', snr_db));
end
        set(hKpiVal(4), 'String', sprintf('%d', win_count));
if ~isempty(t_start)
            update_timer();
end
        drawnow limitrate;
end
function update_classifier_probs(probs)
if ~ishandle(hFig), return; end
        probs = double(probs(:)');
if length(probs) == 3
            probs = [probs(1), probs(3)];
elseif length(probs) ~= 2
            warning('updateClassifierProbs: expected 1x2 or 1x3, got 1x%d', length(probs));
return;
end
        probs = max(0, min(1, probs));
        update_prob_panel(hClassLabel, hClassBg, hClassFill, hClassVal, ...
                          probs, class_colors_bright, C);
        drawnow limitrate;
end
function update_ed_probs(p_detected)
if ~ishandle(hFig), return; end
        p_detected = max(0, min(1, double(p_detected)));
        probs = [1 - p_detected, p_detected];
        update_prob_panel(hEDLabel, hEDBg, hEDFill, hEDVal, ...
                          probs, ed_colors_bright, C);
        drawnow limitrate;
end
function set_status(msg, color)
if ~ishandle(hFig), return; end
switch lower(color)
case 'red',    col = C.red;
case 'green',  col = C.green;
case 'yellow', col = C.amber;
case 'orange', col = C.orange;
case 'blue',   col = C.cyan;
otherwise,     col = C.textHi;
end
        set(hStatus, 'String', ['  ' msg], 'ForegroundColor', col);
        drawnow limitrate;
end
function set_current_gain(g, k, n)
if live_mode || ~ishandle(hFig), return; end
try
            cdata = repmat(C.border, n, 1);
            cdata(k,:) = C.amber;
            set(hGainBar, 'FaceColor', 'flat', 'CData', cdata);
catch
end
        drawnow limitrate;
end
function add_gain_result(g, snr, p)
if live_mode || ~ishandle(hFig), return; end
        idx = find(gain_list == g, 1);
if isempty(idx), return; end
        snr_results(idx) = snr;
        y = snr_results; y(isnan(y)) = 0;
        set(hGainBar, 'YData', y);
        set(hGainLine, 'YData', snr_results);
        drawnow limitrate;
end
function set_sweep_start(t)
        t_start = t;
end
function update_nf(nf)
        nf_lin = nf;
end
function update_timer()
if ~ishandle(hFig) || isempty(t_start), return; end
        elapsed = seconds(datetime('now') - t_start);
        mm = floor(elapsed/60); ss = mod(round(elapsed), 60);
        set(hTimerVal, 'String', sprintf('%02d:%02d', mm, ss));
if total_s > 0
            frac = min(1, elapsed / total_s);
            set(hProgFill, 'Position', [0 0.032 frac 0.014]);
            set(hProgLabel, 'String', sprintf('%d %%', round(frac*100)));
end
if ~live_mode && ~isempty(hRemainVal)
            remaining = max(0, total_s - elapsed);
            mm = floor(remaining/60); ss = mod(round(remaining), 60);
            set(hRemainVal, 'String', sprintf('%02d:%02d', mm, ss));
end
end
function finalize_sweep(ok, elapsed_s, captured, gl, NF)  %#ok<INUSD>
if ~ishandle(hFig), return; end
if ok
            set_status(sprintf('Sweep complete. Elapsed %.0f s.', elapsed_s), 'green');
else
            set_status('Sweep complete with WARNINGS.', 'orange');
end
end
end
% Local helpers
function [hLab, hBg, hFill, hVal] = build_prob_bars(hFig, panel_x, panel_y, ...
        panel_h, panel_w, n, names, colors, C)
% Build n probability-bar rows inside a panel.
% Reserve the top 0.024 of panel_h for the title (drawn by the caller).
    title_reserve = 0.026;
    bar_area_y  = panel_y + 0.003;
    bar_area_h  = panel_h - title_reserve;
    row_h       = bar_area_h / n;
    label_w     = panel_w * 0.22;
    val_w       = panel_w * 0.16;
    bar_x       = panel_x + label_w + 0.005;
    bar_w       = panel_w - label_w - val_w - 0.010;
    hLab  = gobjects(n,1);
    hBg   = gobjects(n,1);
    hFill = gobjects(n,1);
    hVal  = gobjects(n,1);
for i = 1:n
        row_y = bar_area_y + (n-i)*row_h + row_h*0.15;
        row_inner_h = row_h * 0.65;
        hLab(i) = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[panel_x+0.005 row_y label_w-0.008 row_inner_h], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',9, 'FontWeight','bold', ...
'HorizontalAlignment','left', 'String',['  ' names{i}]);
        hBg(i) = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[bar_x row_y bar_w row_inner_h], ...
'BackgroundColor',C.border, 'String','');
        hFill(i) = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[bar_x row_y 0.001 row_inner_h], ...
'BackgroundColor',colors(i,:), 'String','');
        hVal(i) = uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[bar_x+bar_w+0.003 row_y val_w-0.005 row_inner_h], ...
'BackgroundColor',C.panel, 'ForegroundColor',C.textMid, ...
'FontName','Courier New', 'FontSize',10, 'FontWeight','bold', ...
'HorizontalAlignment','right', 'String','0.00');
end
end
function update_prob_panel(hLab, hBg, hFill, hVal, probs, colors, C)
    [~, win] = max(probs);
for i = 1:length(probs)
        pos = get(hBg(i), 'Position');
        new_w = max(pos(3) * probs(i), 0.0005);
        set(hFill(i), 'Position', [pos(1) pos(2) new_w pos(4)]);
        set(hVal(i), 'String', sprintf('%.2f', probs(i)));
if i == win
            set(hLab(i), 'ForegroundColor', colors(i,:));
            set(hVal(i), 'ForegroundColor', colors(i,:));
else
            set(hLab(i), 'ForegroundColor', C.textMid);
            set(hVal(i), 'ForegroundColor', C.textMid);
end
end
end
function panel_box(hFig, x, y, w, h, C)
    uicontrol(hFig, 'Style','text', 'Units','normalized', ...
'Position',[x y w h], 'BackgroundColor',C.panel, ...
'ForegroundColor',C.border, 'String','');
end
function cmap = custom_colormap(C)  %#ok<INUSD>
    n = 256;
    cmap = zeros(n,3);
    p1 = [0.03 0.05 0.09];
    p2 = [0.06 0.25 0.45];
    p3 = [0.00 0.70 0.85];
    p4 = [1.00 0.75 0.00];
    p5 = [1.00 0.95 0.70];
    pts = [p1; p2; p3; p4; p5];
    t = linspace(0,1,size(pts,1));
    tn = linspace(0,1,n);
for ch = 1:3
        cmap(:,ch) = interp1(t, pts(:,ch), tn, 'linear');
end
end
