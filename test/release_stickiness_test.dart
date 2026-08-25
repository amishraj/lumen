import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/sources/realdebrid_service.dart';

/// Episode two of a binge should look and sound like episode one.
///
/// Each episode used to resolve on its own, so a season could hop between
/// release teams from one episode to the next: different encode, different
/// loudness, different subtitle timing, sometimes a different audio track
/// order. Neither pick was wrong on its own — they just weren't the same one.
/// So the release that is playing now biases the next one, as a tie-breaker
/// inside the same sane pool the generic picker already uses.
void main() {
  RdStream s(String label, {String quality = '1080p', int? mb = 1800}) =>
      RdStream(url: 'http://x/$label', quality: quality, label: label, sizeMb: mb);

  group('release signature', () {
    test('reads the group, service, source, codec and audio', () {
      final sig = RealDebridService.releaseSignature(
          'The.Show.S02E05.1080p.NF.WEB-DL.DDP5.1.H.264-NTb');
      expect(sig['group'], 'ntb');
      expect(sig['service'], 'nf');
      expect(sig['source'], 'webdl');
      expect(sig['codec'], 'h264');
      expect(sig['audio'], 'ddp5.1');
    });

    test('does not mistake a trailing resolution or codec for a group', () {
      expect(RealDebridService.releaseSignature('Some.Movie.2019-1080p')['group'],
          isNull);
      expect(RealDebridService.releaseSignature('Some.Movie-x264')['group'],
          isNull);
      expect(RealDebridService.releaseSignature('Some.Movie.2019-2019')['group'],
          isNull);
    });

    test('matches tags as whole tokens, never inside a word', () {
      // "nf" lives inside "Confessions" — that is not a Netflix release.
      final sig =
          RealDebridService.releaseSignature('Confessions.S01E01.1080p-XYZ');
      expect(sig['service'], isNull);
      expect(sig['group'], 'xyz');
    });

    test('is empty for a name that declares nothing', () {
      expect(RealDebridService.releaseSignature(''), isEmpty);
      expect(RealDebridService.releaseSignature('episode 5'), isEmpty);
    });
  });

  group('pickLike', () {
    final pool = [
      s('The.Show.S02E06.1080p.WEB-DL.DD5.1.H.264-FLUX'),
      s('The.Show.S02E06.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb'),
      s('The.Show.S02E06.1080p.BluRay.x265-RARBG'),
    ];

    test('follows the release team the last episode used', () {
      final pick = RealDebridService.pickLike(
          pool, 'The.Show.S02E05.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb',
          isEpisode: true);
      expect(pick!.label, contains('-NTb'));
    });

    test('falls back to the service and source when the team is gone', () {
      final withoutNtb = [pool.first, pool.last];
      final pick = RealDebridService.pickLike(
          withoutNtb, 'The.Show.S02E05.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb',
          isEpisode: true);
      // FLUX shares WEB-DL, DD/DDP audio family and H.264; RARBG shares none.
      expect(pick!.label, contains('-FLUX'));
    });

    test('is exactly pickBest when nothing resembles the last release', () {
      final unrelated = [
        s('Other.Show.S01E01.1080p.HDTV.XviD-AAAA'),
        s('Other.Show.S01E01.1080p.HDTV.XviD-BBBB'),
      ];
      expect(
        RealDebridService.pickLike(unrelated, 'Nothing.Like.This-ZZZZ',
                isEpisode: true)!
            .label,
        RealDebridService.pickBest(unrelated, isEpisode: true)!.label,
      );
    });

    test('never talks itself into a file outside the sane size band', () {
      final withRemux = [
        s('The.Show.S02E06.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb', mb: 40000),
        s('The.Show.S02E06.1080p.WEB-DL.DD5.1.H.264-FLUX', mb: 1900),
      ];
      final pick = RealDebridService.pickLike(
          withRemux, 'The.Show.S02E05.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb',
          isEpisode: true);
      expect(pick!.label, contains('-FLUX'),
          reason: 'a 40 GB match is still a 40 GB file');
    });

    test('an empty preference is just the generic pick', () {
      expect(RealDebridService.pickLike(pool, null, isEpisode: true)!.label,
          RealDebridService.pickBest(pool, isEpisode: true)!.label);
      expect(RealDebridService.pickLike(pool, '', isEpisode: true)!.label,
          RealDebridService.pickBest(pool, isEpisode: true)!.label);
    });

    test('an empty candidate list stays null', () {
      expect(RealDebridService.pickLike(const [], 'anything'), isNull);
    });
  });
}
