import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/dash_manifest.dart';

void main() {
  final manifest = Uri.parse('https://cdn.example/redirected/video.mpd');

  test('resolves DASH templates for video and the main audio track', () {
    final result = readDashManifest(r'''
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT3S">
  <BaseURL>media/</BaseURL>
  <Period>
    <AdaptationSet mimeType="video/mp4">
      <SegmentTemplate timescale="1" duration="1" startNumber="2"
        initialization="$RepresentationID$/init.mp4"
        media="$RepresentationID$/$Number%03d$.m4s?key=a&amp;b=1" />
      <Representation id="low" height="360" bandwidth="500000" />
      <Representation id="high" height="1080" bandwidth="3500000" />
    </AdaptationSet>
    <AdaptationSet mimeType="audio/mp4" lang="en">
      <Role value="main"/>
      <Representation id="audio" bandwidth="64000">
        <SegmentTemplate timescale="1000" presentationTimeOffset="1000"
          initialization="audio/init.mp4" media="audio/$Time$.m4s">
          <SegmentTimeline><S t="1000" d="1000" r="-1"/></SegmentTimeline>
        </SegmentTemplate>
      </Representation>
    </AdaptationSet>
    <AdaptationSet mimeType="audio/mp4" lang="fr">
      <Representation id="other" bandwidth="128000"><BaseURL>other.mp4</BaseURL></Representation>
    </AdaptationSet>
  </Period>
</MPD>
''', manifest);
    expect(result.video.map((part) => part.uri.path), [
      '/redirected/media/high/init.mp4',
      '/redirected/media/high/002.m4s',
      '/redirected/media/high/003.m4s',
      '/redirected/media/high/004.m4s',
    ]);
    expect(result.video.last.uri.queryParameters, {'key': 'a', 'b': '1'});
    expect(result.audio!.map((part) => part.uri.pathSegments.last), [
      'init.mp4',
      '1000.m4s',
      '2000.m4s',
      '3000.m4s',
    ]);
  });

  test('preserves DASH byte ranges and complete SegmentBase tracks', () {
    final result = readDashManifest('''
<MPD><Period>
  <AdaptationSet mimeType="video/mp4">
    <Representation id="v"><BaseURL>video.mp4</BaseURL><SegmentList>
      <Initialization range="0-99"/><SegmentURL mediaRange="100-199"/>
    </SegmentList></Representation>
  </AdaptationSet>
  <AdaptationSet mimeType="audio/mp4">
    <Representation id="a"><BaseURL>audio.mp4</BaseURL><SegmentBase indexRange="100-199"/></Representation>
  </AdaptationSet>
</Period></MPD>
''', manifest);
    expect(result.video.map((part) => part.range), [
      (start: 0, end: 99),
      (start: 100, end: 199),
    ]);
    expect(result.audio!.single.range, isNull);
    expect(result.audio!.single.uri.path, '/redirected/audio.mp4');
  });

  test('detects DASH MIME and rejects protected or dynamic manifests', () {
    expect(
      isDashVideo(
        manifest.resolve('stream'),
        mimeType: 'application/dash+xml; charset=utf-8',
      ),
      isTrue,
    );
    expect(
      () => readDashManifest('<MPD type="dynamic"><Period/></MPD>', manifest),
      throwsFormatException,
    );
    expect(
      () => readDashManifest(
        '<MPD><Period><ContentProtection/></Period></MPD>',
        manifest,
      ),
      throwsFormatException,
    );
    expect(
      () => readDashManifest('<!DOCTYPE MPD SYSTEM "outside"><MPD/>', manifest),
      throwsFormatException,
    );
  });
}
