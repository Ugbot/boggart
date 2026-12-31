"""Differential corpus: identical byte streams for the native core and the oracle.

Three families, all deterministic so a captured fixture can be rechecked:
- conformance: esctest-style single-feature transcripts, one escape family each,
  so a divergence names the sequence that caused it;
- sessions: byte transcripts recorded from real full-screen programs
  (tests/fixtures/vt-sessions, see capture_sessions.py);
- fuzz: seeded random streams mixing text, UTF-8 clusters, C0 controls and
  CSI/ESC/OSC sequences, cut into random chunks so parser state crosses feeds.
"""
from __future__ import annotations
from pathlib import Path
import random
import re

ROOT = Path(__file__).resolve().parents[2]
SESSIONS = ROOT / 'tests/fixtures/vt-sessions'
ESC = '\x1b'
CSI = ESC + '['
OSC = ESC + ']'
FUZZ_SEED = 20261222
FUZZ_CASES = 120


def chunks(data, rng, largest):
    """Cut bytes at random points, including inside UTF-8 and escapes."""
    out, i = [], 0
    while i < len(data):
        n = rng.randint(1, largest)
        out.append(data[i:i + n].hex())
        i += n
    return out or ['']


def case(family, name, columns, rows, data, cuts=None):
    if isinstance(data, str):
        data = data.encode('utf-8')
    feeds = chunks(data, cuts, 97) if cuts else [data.hex()]
    return {'family': family, 'name': name, 'columns': columns, 'rows': rows, 'feeds': feeds}


FILL = ''.join(chr(ord('a') + i % 26) for i in range(24 * 8))


def filled(columns=24, rows=8):
    # A full screen of distinct letters makes every erase/insert/delete visible.
    return CSI + 'H' + FILL[:columns * rows] + CSI + 'H'


CONFORMANCE = [
    # Cursor movement and its clamping at margins.
    ('cup_basic', CSI + '3;5HX' + CSI + 'HY' + CSI + ';7HZ'),
    ('cup_clamps', CSI + '99;99HX' + CSI + '0;0HY'),
    ('cuu_cud_cuf_cub', CSI + '4;4H' + CSI + '2AU' + CSI + '3BD' + CSI + '5CF' + CSI + '9DB'),
    ('cursor_zero_param_is_one', CSI + '5;5H' + CSI + '0A' + CSI + '0D' + 'X'),
    ('cnl_cpl', CSI + '3;8HA' + CSI + '2EB' + CSI + '1FC'),
    ('cha_hpa_vpa', CSI + '5GA' + CSI + '3dB' + CSI + '10`C'),
    ('hvp', CSI + '2;3fX'),
    ('hpr_vpr', CSI + '2;2H' + CSI + '3aA' + CSI + '2eB'),
    # Erase families.
    ('ed_below', filled() + CSI + '4;6H' + CSI + 'J'),
    ('ed_above', filled() + CSI + '4;6H' + CSI + '1J'),
    ('ed_all', filled() + CSI + '4;6H' + CSI + '2J' + 'X'),
    ('ed_scrollback', 'a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh\r\ni\r\nj' + CSI + '3J'),
    ('el_right', filled() + CSI + '2;6H' + CSI + 'K'),
    ('el_left', filled() + CSI + '2;6H' + CSI + '1K'),
    ('el_all', filled() + CSI + '2;6H' + CSI + '2K'),
    ('ech', filled() + CSI + '2;6H' + CSI + '4X'),
    ('ech_past_edge', filled() + CSI + '2;20H' + CSI + '99X'),
    ('erase_keeps_bg', CSI + '44m' + filled() + CSI + '3;3H' + CSI + 'K' + CSI + '5;1H' + CSI + '3X'),
    # Insert/delete characters and lines.
    ('ich', filled() + CSI + '2;3H' + CSI + '4@'),
    ('dch', filled() + CSI + '2;3H' + CSI + '4P'),
    ('il', filled() + CSI + '3;1H' + CSI + '2L'),
    ('dl', filled() + CSI + '3;1H' + CSI + '2M'),
    ('il_dl_in_region', filled() + CSI + '2;5r' + CSI + '3;1H' + CSI + 'L' + CSI + '4;1H' + CSI + '2M'),
    ('il_outside_region_ignored', filled() + CSI + '3;5r' + CSI + '7;1H' + CSI + 'L'),
    ('irm_insert_mode', 'abcdef' + CSI + '1;3H' + CSI + '4hXY' + CSI + '4lZ'),
    # Scrolling and margins.
    ('su_sd', filled() + CSI + '2S' + CSI + '1T'),
    ('su_in_region', filled() + CSI + '3;6r' + CSI + '2S'),
    ('decstbm_lf_scrolls_region', filled() + CSI + '2;4r' + CSI + '4;1H\nX\nY'),
    ('decstbm_homes_cursor', CSI + '5;5H' + CSI + '2;6rX'),
    ('decstbm_invalid_ignored', CSI + '6;2rX'),
    ('ind_ri_nel', CSI + '8;1H' + ESC + 'DA' + CSI + 'H' + ESC + 'MB' + ESC + 'EC'),
    ('ri_at_region_top', filled() + CSI + '3;6r' + CSI + '3;1H' + ESC + 'M' + 'X'),
    ('decom_origin_mode', CSI + '3;6r' + CSI + '?6h' + CSI + 'HA' + CSI + '99;1HB' + CSI + '?6lC'),
    ('decslrm_margins', CSI + '?69h' + CSI + '3;10s' + filled() + CSI + '?69h' + CSI + '3;10s' + CSI + '2;1H' + CSI + '2@'),
    # Tabs.
    ('tab_default_stops', 'a\tb\tc\td'),
    ('hts_tbc', CSI + '3g' + CSI + '1;5H' + ESC + 'H' + CSI + '1;12H' + ESC + 'H' + CSI + 'H\tA\tB\tC'),
    ('tbc_current', CSI + '1;9H' + CSI + '0g' + CSI + 'H\tX'),
    ('cht_cbt', CSI + '2IA' + CSI + '1ZB'),
    # Wrapping and autowrap mode.
    ('autowrap', 'x' * 30),
    ('pending_wrap_then_cr', 'x' * 24 + '\rY'),
    ('pending_wrap_then_cup', 'x' * 24 + CSI + '3;3HY'),
    ('decawm_off', CSI + '?7l' + 'y' * 30 + CSI + '?7h'),
    ('bs_at_left_edge', '\b\bA'),
    ('bs_from_pending_wrap', 'x' * 24 + '\bZ'),
    ('lf_vt_ff', 'A\nB\x0bC\x0cD'),
    ('cr_lf_crlf', 'ab\rc\r\nd'),
    # Save/restore and resets.
    ('decsc_decrc', CSI + '31m' + CSI + '3;4H' + ESC + '7' + CSI + '0m' + CSI + 'H' + ESC + '8X'),
    ('scosc_scorc', CSI + '3;4H' + CSI + 's' + CSI + 'H' + CSI + 'uX'),
    ('decrc_without_save', CSI + '5;5H' + ESC + '8X'),
    ('ris', CSI + '31m' + filled() + ESC + 'cX'),
    ('decstr', CSI + '31m' + CSI + '2;5r' + CSI + '?7l' + CSI + '!p' + CSI + '8;1H' + 'z' * 30),
    ('decaln', ESC + '#8' + CSI + '3;3HX'),
    # Character rendition.
    ('sgr_basic', CSI + '1mB' + CSI + '2mF' + CSI + '3mI' + CSI + '4mU' + CSI + '5mK' + CSI + '7mR' + CSI + '8mH' + CSI + '9mS' + CSI + '0mN'),
    ('sgr_reset_each', CSI + '1;3;4mA' + CSI + '22mB' + CSI + '23mC' + CSI + '24mD' + CSI + '27;28;29mE'),
    ('sgr_colors_16', CSI + '31mr' + CSI + '42mg' + CSI + '93mb' + CSI + '104my' + CSI + '39;49md'),
    ('sgr_colors_256', CSI + '38;5;196mA' + CSI + '48;5;21mB' + CSI + '38;5;0mC'),
    ('sgr_colors_rgb', CSI + '38;2;1;2;3mA' + CSI + '48;2;250;128;0mB'),
    ('sgr_colon_forms', CSI + '38:2::10:20:30mA' + CSI + '4:3mB' + CSI + '58:5:9mC' + CSI + '58;2;7;8;9mD' + CSI + '59mE'),
    ('sgr_underline_styles', CSI + '4:1mA' + CSI + '4:2mB' + CSI + '21mC' + CSI + '4:4mD' + CSI + '4:5mE' + CSI + '4:0mF'),
    ('sgr_overline', CSI + '53mA' + CSI + '55mB'),
    ('sgr_empty_is_reset', CSI + '1;31mA' + CSI + 'mB'),
    ('sgr_bad_extended', CSI + '38;5mA' + CSI + '38;2;1mB' + CSI + '38;9;1mC'),
    ('decsca_protected', CSI + '1"qPR' + CSI + '0"qNO' + CSI + 'H' + CSI + '?K'),
    # Alternate screens.
    ('alt_1049', 'primary' + CSI + '?1049h' + 'alt' + CSI + '?1049l' + 'X'),
    ('alt_1049_cursor', CSI + '3;3H' + CSI + '?1049h' + CSI + 'H' + 'alt' + CSI + '?1049lX'),
    ('alt_47', 'primary' + CSI + '?47h' + 'alt' + CSI + '?47l' + 'X'),
    ('alt_1047_clears', CSI + '?1047h' + 'alt' + CSI + '?1047l' + CSI + '?1047h' + 'Y'),
    ('alt_does_not_scrollback', CSI + '?1049h' + '\r\n'.join('line%d' % i for i in range(12)) + CSI + '?1049l'),
    # Repetition and character sets.
    ('rep', 'ab' + CSI + '5b' + CSI + '0bC'),
    ('dec_special_graphics', ESC + '(0' + 'lqqk\r\nx  x\r\nmqqj' + ESC + '(B' + 'ok'),
    ('so_si_g1', ESC + ')0' + '\x0e' + 'qqq' + '\x0f' + 'qqq'),
    # Unicode width and clusters.
    ('wide_basic', '日本語'),
    ('wide_at_edge_wraps', 'x' * 23 + '日'),
    ('wide_overwrite_tail', '日本' + CSI + '1;2HX'),
    ('wide_overwrite_head', '日本' + CSI + '1;1HY'),
    ('combining', 'e\u0301a\u0308\u0323'),
    ('zwj_emoji', '\U0001f469\u200d\U0001f4bb|\U0001f468\u200d\U0001f469\u200d\U0001f467'),
    ('flags_and_vs16', '\U0001f1ec\U0001f1e7\U0001f1fa\U0001f1f8|\u2764\ufe0f|\u2764'),
    ('combining_at_line_start', '\u0301x'),
    ('mode_2027_off', CSI + '?2027l' + '\U0001f469\u200d\U0001f4bbe\u0301'),
    ('invalid_utf8', b'a\xffb\xc3c\xe2\x82d\xf0\x9f\x98e'),
    ('c1_8bit_ignored_as_utf8', b'a\xc2\x9b31mb'),
    # Hyperlinks and other OSC/DCS/APC strings.
    ('osc8_link', OSC + '8;;https://example.com/a\x07link' + OSC + '8;;\x07 plain'),
    ('osc8_id_and_st', OSC + '8;id=x;https://example.com/b' + ESC + '\\two' + OSC + '8;;' + ESC + '\\'),
    ('osc_title_ignored_in_grid', OSC + '0;title\x07' + OSC + '2;other' + ESC + '\\' + 'X'),
    ('dcs_and_apc_swallowed', ESC + 'P1$r0m' + ESC + '\\' + ESC + '_apc data' + ESC + '\\' + 'X'),
    ('unterminated_osc_then_can', OSC + '0;abc\x18X'),
    ('esc_interrupts_csi', CSI + '31' + ESC + '[32mX'),
    ('can_sub_abort', CSI + '31\x18X' + CSI + '1\x1aY'),
    ('c0_inside_csi', CSI + '2\r;5HX'),
    ('csi_private_unknown', CSI + '>1;2;3uX' + CSI + '?1234hY' + CSI + '=5cZ'),
    ('csi_many_params', CSI + ';'.join(['1'] * 40) + 'mX'),
    ('csi_huge_param', CSI + '99999999999A' + CSI + '1;99999999999HX'),
    # Rules the BMUX-23 fuzz streams exposed, one per case, minimised from
    # divergent streams with tools/ghostty/minimize_divergence.py.
    ('scorc_ignores_params', CSI + '3;4H' + ESC + '7' + CSI + 'H' + CSI + ';4uX'),
    ('il_dl_zero_count', filled() + CSI + '3;3H' + CSI + '0L' + CSI + '0MX'),
    ('su_sd_zero_count', filled() + CSI + '0S' + CSI + '0TX'),
    ('ich_dch_zero_count', filled() + CSI + '2;3H' + CSI + '0@' + CSI + '0PX'),
    ('cht_cbt_hpr_vpr_zero_count', CSI + '2;3H' + CSI + '0IA' + CSI + '0ZB' + CSI + '0aC' + CSI + '0eD'),
    ('su_sd_keep_pending_wrap', 'x' * 24 + CSI + 'S' + CSI + 'TY'),
    ('tab_keeps_pending_wrap', 'x' * 24 + '\tY'),
    ('cbt_keeps_pending_wrap', 'x' * 24 + CSI + 'ZY'),
    ('ri_at_top_keeps_pending_wrap', 'x' * 24 + ESC + 'MY'),
    ('c1_byte_after_esc', b'\x1b\x96P\x1b\x97Q' + CSI.encode() + b'3;1H\x1b\x8dR\x1b\x88'),
    ('osc8_survives_decrc', OSC + '8;;https://example.com/c' + ESC + '\\' + ESC + '7' + CSI + '2;2H' + ESC + '8X'),
    ('wide_overwrite_blank_has_bg_only', CSI + '4;41m' + '日' + CSI + '1;1Ha' + CSI + '2m' + '本' + CSI + 'Db'),
    ('wide_over_wide_keeps_spacer_head', 'x' * 23 + '日' + CSI + '2;1H' + '本'),
    ('spacer_head_protected', CSI + '1"q' + 'x' * 23 + '日' + CSI + '0"q' + CSI + 'H' + CSI + '?2J'),
    ('el_keeps_previous_spacer_head', 'x' * 23 + '日' + CSI + '2;1H' + CSI + '2K'),
    ('ich_keeps_previous_spacer_head', 'x' * 23 + '日' + CSI + '2;1H' + CSI + '@'),
    ('ech_clears_spacer_head', 'x' * 23 + CSI + '9m' + '日' + CSI + '0m' + CSI + '1;5H' + CSI + 'X'),
    ('dch_clears_spacer_head', 'x' * 23 + CSI + '9m' + '日' + CSI + '0m' + CSI + '1;5H' + CSI + 'P'),
    ('decaln_keeps_scrollback_spacer_head', 'x' * 23 + '日' + CSI + '8;1H\n' + ESC + '#8'),
    ('region_from_top_feeds_scrollback', filled() + CSI + '1;4r' + CSI + '4;1H\n\n' + CSI + 'S'),
    ('alt_1049_reset_restores_on_primary', CSI + '3;3H' + ESC + '7' + CSI + 'H' + CSI + '?1049lX'),
    ('alt_1049_clear_without_pen_bg', CSI + '42m' + CSI + '?1049hX' + CSI + '?1049h'),
    ('cursor_motion_margin_sides', CSI + '3;6r' + CSI + 'H' + CSI + '10EA' + CSI + '8;1H' + CSI + '10AB' + CSI + 'r'
     + CSI + '?69h' + CSI + '3;10s' + CSI + '1;5H' + CSI + '9DC'),
    ('cha_hpr_vpr_origin_offset', CSI + '2;5r' + CSI + '?6h' + CSI + '3GX' + CSI + '2aY' + CSI + '9eZ'),
    ('insert_mode_wide_at_edge', 'x' * 20 + 'abc' + CSI + '2;1Hdefg' + CSI + '1;24H' + CSI + '4h' + '日' + CSI + '4l'),
    ('pending_wrap_off_edge_no_row_wrap', 'x' * 24 + CSI + 'Z' + 'Y'),
    # A cluster that widens is a print of its own: the cells it writes take the
    # pen, link and protection of now, not those of the glyph it widens.
    ('widen_tail_takes_pen', CSI + '31m' + '\u2764' + CSI + '1;44m' + '\ufe0f' + 'x'),
    ('widen_tail_takes_link', OSC + '8;;https://example.com/d\x07' + '\u2764' + OSC + '8;;\x07' + '\ufe0f'
     + '\u2764' + OSC + '8;;https://example.com/e\x07' + '\ufe0f' + OSC + '8;;\x07'),
    ('widen_tail_takes_protection', '\u2764' + CSI + '1"q' + '\ufe0f' + CSI + '0"q'),
    ('widen_at_edge_moves_with_pen', 'x' * 23 + CSI + '31m' + '\u2764' + CSI + '44m' + '\ufe0f' + CSI + '0m' + 'y'),
    ('widen_regional_indicator', CSI + '31m' + '\U0001f1ec' + CSI + '42m' + '\U0001f1e7' + 'x'),
    ('widen_then_mark_keeps_tail', '\u2764' + CSI + '44m' + '\ufe0f' + CSI + '0m' + '\u0301' + 'x'),
    ('widen_then_ich_in_margins', '\u2764' + CSI + '44m' + '\ufe0f' + CSI + '0m' + CSI + '?69h' + CSI + '1;10s' + CSI + '2@'),
    ('widen_over_wide', 'a日' + CSI + '1;1H' + '\u2764' + CSI + '44m' + '\ufe0f'),
    ('narrow_tail_keeps_pen_and_link', CSI + '44m' + OSC + '8;;https://example.com/f\x07' + '\u231a'
     + OSC + '8;;\x07' + CSI + '0m' + '\ufe0e' + CSI + '1;6HX'),
    ('narrow_keeps_previous_spacer_head', 'x' * 23 + '\u231a' + '\ufe0e' + 'y'),
    # Reverse wrap: modes 45 (soft wraps only) and 1045 (any row).
    ('reverse_wrap_soft', CSI + '?45h' + 'x' * 26 + CSI + '4DY'),
    ('reverse_wrap_bs', CSI + '?45h' + 'x' * 25 + '\b\bY'),
    ('reverse_wrap_hard_row_stops', CSI + '?45h' + 'ab\r\ncd' + CSI + '9DY'),
    ('reverse_wrap_pending_wrap', CSI + '?45h' + 'x' * 24 + '\bY' + CSI + '2;1H' + 'x' * 24 + CSI + '3DZ'),
    ('reverse_wrap_top_stops', CSI + '?45h' + CSI + '3;6r' + CSI + '2;1H' + CSI + 'DY' + CSI + '3;1H' + '\bZ'),
    ('reverse_wrap_needs_decawm', CSI + '?45h' + 'x' * 26 + CSI + '?7l' + CSI + '9DY'),
    ('reverse_wrap_reset', CSI + '?45h' + CSI + '?1045h' + CSI + '?45l' + CSI + '?1045l' + 'x' * 26 + CSI + '9DY'),
    ('reverse_wrap_decstr', CSI + '?45h' + CSI + '?1045h' + CSI + '!p' + 'x' * 26 + CSI + '9DY'),
    ('reverse_wrap_extended_hard_row', CSI + '?1045h' + 'ab\r\ncd' + CSI + '4DY'),
    ('reverse_wrap_extended_top_to_bottom', CSI + '?1045h' + CSI + '3;6r' + CSI + '3;1H' + '\bY'),
    ('reverse_wrap_extended_many_laps', CSI + '?1045h' + CSI + '3;6r' + CSI + '4;5H' + CSI + '65535DY'),
    ('reverse_wrap_extended_above_region', CSI + '?1045h' + CSI + '4;6r' + CSI + '2;3H' + CSI + '99DY'),
    ('reverse_wrap_extended_beats_45', CSI + '?45h' + CSI + '?1045h' + 'ab\r\ncd' + CSI + '4DY'),
    ('reverse_wrap_margins', CSI + '?1045h' + CSI + '?69h' + CSI + '3;10s' + CSI + '4;4H' + CSI + '4DY'
     + CSI + '6;2H' + CSI + '3DZ'),
    ('el_left_clears_pending_wrap', 'x' * 24 + CSI + '1KY'),
    ('ed_above_clears_pending_wrap', 'x' * 24 + CSI + '1JY'),
    ('el_left_full_row_keeps_wrap', 'x' * 26 + CSI + '1;24H' + CSI + '1K'),
    ('ed_above_full_row_keeps_wrap', 'x' * 50 + CSI + '2;24H' + CSI + '1J'),
    ('cnl_cpl_left_margin', CSI + '?69h' + CSI + '3;10s' + CSI + '2;5H' + CSI + 'EA' + CSI + '2;5H' + CSI + 'FB'
     + CSI + '4;2H' + CSI + 'EC'),
    ('cbt_to_column_0_joins_nothing', 'ab' + CSI + '1;24H' + 'x' + CSI + '9Z' + '\u200d' + 'y'),
    ('ed_all_clears_pending_wrap', 'x' * 24 + CSI + '2JY'),
    ('ed_scroll_clear', 'one\r\ntwo\r\nthree' + CSI + '22JX'),
    ('ed_scroll_clear_full', filled() + CSI + '4;6H' + CSI + '22JX'),
    ('ed_scroll_clear_blank_screen', CSI + '5;5H' + CSI + '22JX'),
    ('ed_scroll_clear_background_row', 'a' + CSI + '4;1H' + CSI + '44m' + CSI + '2K' + CSI + '22JX'),
    ('ed_scroll_clear_spaces_count', 'a\r\n\n  ' + CSI + '1;1H' + CSI + '22JX'),
    ('ed_scroll_clear_wrapped_last_row', 'x' * 30 + CSI + '22JY'),
    ('ed_scroll_clear_pending_wrap', 'x' * 24 + CSI + '22JY'),
    ('ed_scroll_clear_margins', filled() + CSI + '3;5r' + CSI + '4;4H' + CSI + '22JX'),
    ('ed_scroll_clear_side_margins', filled() + CSI + '?69h' + CSI + '3;10s' + CSI + '22JX'),
    ('ed_scroll_clear_protected', CSI + '1"q' + 'keep' + CSI + '0"q' + CSI + '?22JX'),
    ('ed_scroll_clear_alternate', 'main' + CSI + '?1049h' + filled() + CSI + '22JX' + CSI + '?1049lY'),
    ('ed_scroll_clear_cursor_below', 'one\r\ntwo' + CSI + '6;5H' + CSI + '22JX'),
    ('ed_scroll_clear_twice', 'one' + CSI + '22Jtwo' + CSI + '22JX'),
    ('xtsave_autowrap', CSI + '?7l' + CSI + '?7s' + CSI + '?7h' + CSI + '?7r' + 'x' * 30),
    ('xtsave_several', CSI + '?6;7s' + CSI + '3;6r' + CSI + '?6h' + CSI + '?7l' + CSI + '?6;7r' + 'x' * 30),
    ('xtsave_origin_homes', CSI + '3;6r' + CSI + '?6h' + CSI + '?6s' + CSI + '?6l' + CSI + '5;5H' + CSI + '?6rX'),
    ('xtrestore_unsaved_is_default', CSI + '?7l' + CSI + '?7r' + 'x' * 30),
    ('xtsave_is_not_a_stack', CSI + '?7l' + CSI + '?7s' + CSI + '?7h' + CSI + '?7s' + CSI + '?7l' + CSI + '?7r' + CSI + '?7r'
     + 'x' * 30),
    ('xtsave_ris_forgets', CSI + '?7l' + CSI + '?7s' + ESC + 'c' + CSI + '?7r' + 'x' * 30),
    ('xtsave_decstr_keeps', CSI + '?7l' + CSI + '?7s' + CSI + '!p' + CSI + '?7r' + 'x' * 30),
    ('xtsave_alternate', 'main' + CSI + '?1049s' + CSI + '?1049h' + 'alt' + CSI + '?1049rX'),
    ('xtsave_unknown_mode', CSI + '?7;4242s' + CSI + '?7l' + CSI + '?4242;7r' + 'x' * 30),
    ('xtsave_alternate_47', 'main' + CSI + '?47s' + CSI + '?47h' + 'alt' + CSI + '?47rX'),
    # Lines that move inside side margins cut the wide glyph lying across one: each
    # half becomes a blank that keeps its own pen, link and protection.
    ('margin_il_cuts_wide', CSI + '4;31m' + 'ab日' + CSI + 'm' + CSI + '?69h' + CSI + '4;10s' + CSI + '42m' + CSI + '1;4H'
     + CSI + 'L'),
    ('margin_dl_cuts_wide_right', CSI + '2;1H' + CSI + '1"q' + 'ab日' + CSI + '0"q' + CSI + '?69h' + CSI + '1;3s' + CSI + '1;1H'
     + CSI + '42m' + CSI + 'M'),
    ('margin_su_cuts_cluster', OSC + '8;;https://example.com/g\x07' + 'ab\u2764' + CSI + '44m' + '\ufe0f' + CSI + 'm'
     + OSC + '8;;\x07' + CSI + '?69h' + CSI + '4;10s' + CSI + '45m' + CSI + 'S'),
    ('margin_shift_drops_spacer_head', 'x' * 23 + '日' + CSI + '?69h' + CSI + '2;5s' + CSI + '1;2H' + CSI + 'L'),
    ('margin_shift_keeps_spacer_head', 'x' * 23 + '日' + CSI + '?69h' + CSI + '3;5s' + CSI + '1;3H' + CSI + 'L'),
    # A spacer head goes with the glyph that wrapped onto the next row, not with
    # another glyph printed there after lines came between.
    ('ech_keeps_stray_spacer_head', 'x' * 23 + '日' + CSI + '2;1H' + CSI + 'L' + '本' + CSI + '2;1H' + CSI + 'X'),
    ('dch_keeps_stray_spacer_head', 'x' * 23 + '日' + CSI + '2;1H' + CSI + 'L' + '本' + CSI + '2;1H' + CSI + 'P'),
    # 1047's reset and a second 1049 are ED 2: a pending wrap ends with the text.
    ('alt_1049_again_ends_pending_wrap', CSI + '?1049h' + 'x' * 24 + CSI + '?1049hY'),
    ('alt_1047_reset_ends_pending_wrap', CSI + '?1047h' + 'x' * 24 + CSI + '?1047lY'),
    # One that a back-tab carried to a glyph is still due when the glyph widens.
    ('widen_keeps_carried_pending_wrap', CSI + '3g' + CSI + '3G' + ESC + 'H' + CSI + 'H' + 'ab\u2764' + 'd' * 21 + CSI + 'Z' + '\ufe0fY'),
    ('alt_1049_carries_pending_wrap', 'x' * 24 + CSI + '?1049hY'),
    # A program on the alternate screen cannot clear the primary screen's history.
    ('alt_ed_scrollback_keeps_primary', '\r\n'.join('line%d' % i for i in range(12)) + CSI + '?1049h' + CSI + '3J' + CSI + '?1049l'),
    # Clearing the unprotected cells of a row does not end its soft wrap.
    ('ed_protected_keeps_wrap', ESC + 'V' + 'x' * 30 + ESC + 'W' + 'y' * 30 + CSI + '2J'),
    ('ed_above_protected_keeps_wrap', 'x' * 30 + ESC + 'V' + ESC + 'W' + CSI + '1J'),
    ('ech_protected', ESC + 'V' + 'a日b' + ESC + 'W' + 'c日d' + CSI + '1;2H' + CSI + '6X'),
    ('ed_home_protected_ends_wrap', 'x' * 30 + ESC + 'V' + ESC + 'W' + CSI + 'H' + CSI + 'J'),
    ('ech_after_el_clears_spacer_head', 'x' * 23 + '日' + CSI + '2;1H' + CSI + '2K' + '本' + CSI + '2;1H' + CSI + 'X'),
]


def conformance():
    return [case('conformance', name, 24, 8, data) for name, data in CONFORMANCE]


# Fuzz vocabulary. Weighted toward sequences the native core implements, with
# enough unknown/truncated material that error recovery is exercised too.
TEXT = ['a', 'b', 'Z', ' ', '0', '~', 'é', 'ß', 'Ω', 'Ж', '日', '語', '한', 'e\u0301',
        '\U0001f469\u200d\U0001f4bb', '\U0001f1ec\U0001f1e7', '\u2764\ufe0f', '\u0301', '\u200d', '\ufe0f']
C0 = ['\r', '\n', '\b', '\t', '\x0b', '\x0c', '\x07', '\x00', '\x7f', '\x0e', '\x0f']
CSI_FINALS = 'ABCDEFGHJKLMPSTXZ@`abdefghlmnrsu'


# What a live search adds. The committed streams predate it and must not change
# under their recorded results. Six differences are decisions and are left out,
# or every search would end on them: DEL, ED 22 on the alternate screen, a saved
# 1049 when another mode chose the screen, the background left on the alternate
# screen by its last visitor, ECH from the second half of a glyph that SPA
# protects, and a wide glyph that wraps into side margins two columns apart; see
# docs/terminal-differential.md.
LIVE = ['\ufe0f', '\ufe0e', '\u2764', '\u231a', '\U0001f1ec', '\U0001f1e7', CSI + '1"q', CSI + '0"q']
LIVE_MODES = ['?45', '?1045']
LIVE_SAVED = ['6', '7', '25', '45', '69', '1045', '1049', '6;7', '69;45']
LEAVES_ALTERNATE = re.compile('\x1b\\[[?](47|1047|1049)[lr]')
# DECSCA ends SPA's hold on ECH. Text cut into a CSI makes SPA by itself: the
# second byte of a letter such as Ж runs as one.
ERASE_CHARS = re.compile('\x1b\\[[0-9;]*X')
SIDE_MARGINS = re.compile('\x1b\\[([0-9]+);([0-9]+)s')
SCROLL_CLEAR = re.compile('\x1b\\[22(;[0-9]+)?J')


def live_token(rng, columns, rows):
    token = added_token(rng, columns, rows)
    if SCROLL_CLEAR.fullmatch(token):
        token = CSI + '?1049l' + token
    if ERASE_CHARS.fullmatch(token):
        token = CSI + '1"q' + CSI + '0"q' + token
    margins = SIDE_MARGINS.fullmatch(token)
    if margins and int(margins[2]) - max(int(margins[1]), 1) == 1:
        token = CSI + '%s;%ds' % (margins[1], int(margins[2]) + 1)
    return LEAVES_ALTERNATE.sub(CSI + '49m' + r'\g<0>', token)


def added_token(rng, columns, rows):
    roll = rng.random()
    if roll < 0.12:
        return ''.join(rng.choice(LIVE) for _ in range(rng.randint(1, 3)))
    if roll < 0.18:
        return CSI + rng.choice(LIVE_MODES) + rng.choice('hhhl')
    if roll < 0.24:
        return rng.choice(['\b' * rng.randint(1, 4), CSI + str(rng.randint(1, columns * 3)) + 'D'])
    if roll < 0.27:
        modes, final = rng.choice(LIVE_SAVED), rng.choice('sr')
        chosen = CSI + '?1049' + rng.choice('hl') if modes == '1049' and final == 's' else ''
        return chosen + CSI + '?' + modes + final
    if roll < 0.28:
        return CSI + '22J'
    return fuzz_token(rng, columns, rows).replace('\x7f', '')


def fuzz_token(rng, columns, rows):
    roll = rng.random()
    if roll < 0.40:
        return ''.join(rng.choice(TEXT) for _ in range(rng.randint(1, 8)))
    if roll < 0.52:
        return rng.choice(C0)
    if roll < 0.64:
        params = ';'.join(str(rng.choice([0, 1, 2, 3, 4, 7, 9, 22, 31, 38, 42, 48, 5, 2, 196, rng.randint(0, 255)]))
                          for _ in range(rng.randint(0, 5)))
        return CSI + params + 'm'
    if roll < 0.86:
        final = rng.choice(CSI_FINALS)
        params = ';'.join(str(rng.randint(0, max(columns, rows) + 3)) for _ in range(rng.randint(0, 2)))
        if final in 'hl':
            params = rng.choice(['?7', '?6', '?25', '?1049', '?47', '?1047', '?2027', '4', '?69', '20'])
        if final == 'r':
            top = rng.randint(1, rows)
            params = '%d;%d' % (top, rng.randint(top, rows))
        if final == 's' and rng.random() < 0.5:
            params = '%d;%d' % (rng.randint(1, columns), rng.randint(1, columns))
        return CSI + params + final
    if roll < 0.92:
        return ESC + rng.choice(['7', '8', 'D', 'E', 'M', 'H', '(0', '(B', ')0', '#8', '=', '>'])
    if roll < 0.95:
        return OSC + '8;;https://example.com/' + str(rng.randint(0, 9)) + rng.choice(['\x07', ESC + '\\'])
    if roll < 0.97:
        return OSC + '8;;' + rng.choice(['\x07', ESC + '\\'])
    # Truncated or malformed: a sequence cut off by the next token.
    return rng.choice([ESC, CSI, CSI + '3', OSC + '0;x', ESC + 'P', '\x18', '\x1a'])


def fuzz(seed=FUZZ_SEED, count=FUZZ_CASES, token=fuzz_token):
    rng = random.Random(seed)
    out = []
    for index in range(count):
        columns, rows = rng.choice([(12, 4), (16, 5), (20, 6), (8, 3)])
        tokens = [token(rng, columns, rows) for _ in range(rng.randint(15, 70))]
        # Leaving the alternate screen keeps history comparable across cases.
        data = ''.join(tokens).encode('utf-8')
        if rng.random() < 0.08:
            data += bytes([rng.choice([0x80, 0xc3, 0xe2, 0xf0, 0xff])])
        out.append(case('fuzz', 'fuzz_%d_%03d' % (seed, index), columns, rows, data, rng))
    return out


def sessions():
    out = []
    if SESSIONS.is_dir():
        for path in sorted(SESSIONS.glob('*.bin')):
            out.append(case('session', path.stem, 80, 24, path.read_bytes(), random.Random(path.stem)))
    return out


def cases(seed=FUZZ_SEED, count=FUZZ_CASES):
    return conformance() + sessions() + fuzz(seed, count)
