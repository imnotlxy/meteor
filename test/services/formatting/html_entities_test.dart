import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/formatting/html_entities.dart';

void main() {
  test('decodes named, decimal and hexadecimal references', () {
    expect(
      decodeHtmlEntities('&lt;b&gt; &quot;x&quot; &#39;&apos; &#8212;&#x2603;'),
      '<b> "x" \'\' —☃',
    );
    expect(decodeHtmlEntities('a&hellip; &copy;&nbsp;b'), 'a… © b');
  });

  test('decodes an escaped ampersand only once', () {
    expect(
      decodeHtmlEntities('&amp;quot; &amp;lt;b&amp;gt;'),
      '&quot; &lt;b&gt;',
    );
    expect(decodeHtmlEntities('&amp;#8212;'), '&#8212;');
  });

  test('keeps unknown and unterminated references as written', () {
    expect(decodeHtmlEntities('&bogus; &amp &#65'), '&bogus; &amp &#65');
  });

  test('replaces references to no Unicode scalar value', () {
    expect(
      decodeHtmlEntities('&#0;&#xD800;&#1114112;&#99999999999999999999;'),
      '����',
    );
    expect(decodeHtmlEntities('&#x1F600;'), '😀');
  });
}
