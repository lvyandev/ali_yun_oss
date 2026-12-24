import 'dart:io';

import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  group('Wave 2: DateFormatter.formatHttpDate parity with HttpDate.format', () {
    test('matches dart:io HttpDate.format across weekdays, months, and zones',
        () {
      final List<DateTime> samples = <DateTime>[
        DateTime.utc(2023),
        DateTime.utc(2023, 6, 15, 12, 30, 45),
        DateTime.utc(2024, 2, 29, 23, 59, 59),
        DateTime.utc(2025, 10, 5, 8, 7, 6),
        DateTime.utc(2026, 12, 31, 16, 45, 12),
        DateTime(2026, 7, 4, 9, 15, 30),
        for (int month = 1; month <= 12; month++)
          DateTime.utc(2026, month, 10, month % 24, 5, 9),
        for (int day = 1; day <= 7; day++) DateTime.utc(2026, 3, day, 14),
      ];

      for (final DateTime dt in samples) {
        expect(
          DateFormatter.formatHttpDate(dt),
          equals(HttpDate.format(dt)),
          reason: 'mismatch for $dt',
        );
      }
    });
  });

  group('Wave 2: package:xml parsing & XML entity/multi-CommonPrefixes fixes',
      () {
    test('CompleteMultipartUploadResult decodes XML entities and xmlns', () {
      const String xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<CompleteMultipartUploadResult xmlns="http://doc.oss-cn-hangzhou.aliyuncs.com">
  <Location>https://bucket.oss-cn-hangzhou.aliyuncs.com/a%26b.txt</Location>
  <Bucket>my-bucket</Bucket>
  <Key>dir/a &amp; b &lt;1&gt;.txt</Key>
  <ETag>&quot;3858F62AEEC9284B8A9B2C7D4B2CDAAA-1&quot;</ETag>
  <EncodingType/>
</CompleteMultipartUploadResult>
''';

      final CompleteMultipartUploadResult result =
          CompleteMultipartUploadResult.fromXmlString(xml);

      expect(result.bucket, 'my-bucket');
      expect(result.key, 'dir/a & b <1>.txt');
      expect(result.eTag, '"3858F62AEEC9284B8A9B2C7D4B2CDAAA-1"');
      expect(result.encodingType, isNull);
    });

    test('InitiateMultipartUploadResult parses XML entities and throws on bad XML',
        () {
      const String xml = '''
<InitiateMultipartUploadResult xmlns="http://doc.oss-cn-hangzhou.aliyuncs.com">
  <Bucket>demo-bucket</Bucket>
  <Key>docs/R&amp;D/spec.pdf</Key>
  <UploadId>upload-123</UploadId>
</InitiateMultipartUploadResult>
''';

      final InitiateMultipartUploadResult result =
          InitiateMultipartUploadResult.fromXmlString(xml);
      expect(result.bucket, 'demo-bucket');
      expect(result.key, 'docs/R&D/spec.pdf');
      expect(result.uploadId, 'upload-123');

      expect(
        () => InitiateMultipartUploadResult.fromXmlString('<broken'),
        throwsFormatException,
      );
    });

    test(
      'ListMultipartUploadsResult extracts all multiple CommonPrefixes blocks',
      () {
        const String xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<ListMultipartUploadsResult xmlns="http://doc.oss-cn-hangzhou.aliyuncs.com">
  <Bucket>oss-example</Bucket>
  <KeyMarker/>
  <UploadIdMarker></UploadIdMarker>
  <NextKeyMarker>next/key &amp; 2</NextKeyMarker>
  <NextUploadIdMarker>u-2</NextUploadIdMarker>
  <Delimiter>/</Delimiter>
  <Prefix>uploads/</Prefix>
  <MaxUploads>1000</MaxUploads>
  <IsTruncated>true</IsTruncated>
  <Upload>
    <Key>uploads/a &amp; b.bin</Key>
    <UploadId>u-1</UploadId>
    <Initiated>2026-12-24T01:02:03.000Z</Initiated>
  </Upload>
  <Upload>
    <Key>uploads/broken.bin</Key>
    <UploadId>u-bad</UploadId>
    <Initiated>not-a-date</Initiated>
  </Upload>
  <CommonPrefixes>
    <Prefix>uploads/dir1/</Prefix>
  </CommonPrefixes>
  <CommonPrefixes>
    <Prefix>uploads/dir2 &amp; archive/</Prefix>
  </CommonPrefixes>
  <CommonPrefixes>
    <Prefix>uploads/dir3/</Prefix>
    <Prefix>uploads/dir4/</Prefix>
  </CommonPrefixes>
</ListMultipartUploadsResult>
''';

        final ListMultipartUploadsResult result =
            ListMultipartUploadsResult.fromXmlString(xml);

        expect(result.bucket, 'oss-example');
        expect(result.keyMarker, isNull);
        expect(result.uploadIdMarker, isNull);
        expect(result.nextKeyMarker, 'next/key & 2');
        expect(result.isTruncated, isTrue);
        expect(result.uploads.length, 1);
        expect(result.uploads.single.key, 'uploads/a & b.bin');
        expect(result.uploads.single.uploadId, 'u-1');
        expect(
          result.commonPrefixes,
          equals(<String>[
            'uploads/dir1/',
            'uploads/dir2 & archive/',
            'uploads/dir3/',
            'uploads/dir4/',
          ]),
        );
      },
    );

    test('ListPartsResult parses parts with entities and skips malformed part',
        () {
      const String xml = '''
<ListPartsResult>
  <Bucket>oss-example</Bucket>
  <Key>a &amp; b.zip</Key>
  <UploadId>up-99</UploadId>
  <PartNumberMarker/>
  <NextPartNumberMarker>2</NextPartNumberMarker>
  <MaxParts>1000</MaxParts>
  <IsTruncated>false</IsTruncated>
  <Part>
    <PartNumber>1</PartNumber>
    <LastModified>2026-12-24T00:00:00.000Z</LastModified>
    <ETag>&quot;abc123&quot;</ETag>
    <Size>102400</Size>
  </Part>
  <Part>
    <PartNumber>not-an-int</PartNumber>
    <LastModified>2026-12-24T00:00:00.000Z</LastModified>
    <ETag>"bad"</ETag>
    <Size>100</Size>
  </Part>
</ListPartsResult>
''';

      final ListPartsResult result = ListPartsResult.fromXmlString(xml);
      expect(result.key, 'a & b.zip');
      expect(result.partNumberMarker, isNull);
      expect(result.nextPartNumberMarker, 2);
      expect(result.parts.length, 1);
      expect(result.parts.single.partNumber, 1);
      expect(result.parts.single.eTag, '"abc123"');
      expect(result.parts.single.size, 102400);
    });

    test('PartInfo and UploadInfo fromXmlFragment accept wrapped and unwrapped',
        () {
      const String unwrappedPart = '''
<ETag>&quot;e1&quot;</ETag>
<LastModified>2026-12-24T00:00:00Z</LastModified>
<PartNumber>3</PartNumber>
<Size>2048</Size>
''';
      final PartInfo p1 = PartInfo.fromXmlFragment(unwrappedPart);
      final PartInfo p2 = PartInfo.fromXmlFragment('<Part>$unwrappedPart</Part>');
      expect(p1.partNumber, 3);
      expect(p1.eTag, '"e1"');
      expect(p2.size, 2048);

      final PartInfo roundTrip = PartInfo.fromXmlFragment(p1.toXmlFragment());
      expect(roundTrip.eTag, p1.eTag);
      expect(roundTrip.partNumber, p1.partNumber);
      expect(roundTrip.size, p1.size);

      const String unwrappedUpload = '''
<Key>x &amp; y</Key>
<UploadId>id-1</UploadId>
<Initiated>2026-12-24T01:02:03Z</Initiated>
''';
      final UploadInfo u1 = UploadInfo.fromXmlFragment(unwrappedUpload);
      final UploadInfo u2 =
          UploadInfo.fromXmlFragment('<Upload>$unwrappedUpload</Upload>');
      expect(u1.key, 'x & y');
      expect(u2.uploadId, 'id-1');
    });

    test('OSSException.fromDioException extracts Error Code via XML parser',
        () {
      final RequestOptions req = RequestOptions(path: '/test');
      final DioException dioError = DioException(
        requestOptions: req,
        response: Response<dynamic>(
          requestOptions: req,
          statusCode: 403,
          data: '''
<?xml version="1.0" encoding="UTF-8"?>
<Error>
  <Code>SignatureDoesNotMatch</Code>
  <Message>The request signature we calculated does not match.</Message>
</Error>
''',
        ),
      );
      final OSSException ex = OSSException.fromDioException(dioError);
      expect(ex.type, OSSErrorType.accessDenied);
      expect(ex.ossErrorCode, 'SignatureDoesNotMatch');

      // Non-XML HTML gateway error does not throw.
      final DioException htmlError = DioException(
        requestOptions: req,
        response: Response<dynamic>(
          requestOptions: req,
          statusCode: 502,
          data: '<html><body>502 Bad Gateway</body></html>',
        ),
      );
      final OSSException htmlEx = OSSException.fromDioException(htmlError);
      expect(htmlEx.type, OSSErrorType.serverError);
      expect(htmlEx.ossErrorCode, isNull);
    });
  });
}
