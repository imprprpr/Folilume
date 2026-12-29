import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lumina_read/core/models/book_source.dart';
import 'package:lumina_read/core/sources/book_source_service.dart';
import 'package:lumina_read/core/sources/source_auth_policy.dart';

BookSource _customSource({
  required String id,
  required String baseUrl,
  required String searchUrlTemplate,
  String ruleJson = '',
  String user = '',
  String pass = '',
  String cookie = '',
  BookSourceType type = BookSourceType.customJson,
}) => BookSource(
  id: id,
  name: 'Source $id',
  description: '',
  type: type,
  baseUrl: baseUrl,
  searchUrlTemplate: searchUrlTemplate,
  ruleJson: ruleJson,
  authUsername: user,
  authPassword: pass,
  cookieHeader: cookie,
);

void main() {
  group('Round 2 · E · Strict engine routing & single-label legacy subdomain matrix', () {
    test(
      'explicit engine key with "", whitespace, null, non-string, other engine, or malformed ruleJson ALWAYS stays ordinary customJson GET (0 login POSTs)',
      () async {
        final nonZlibRuleVariants = <String, String>{
          'empty_string': '{"engine":""}',
          'whitespace': '{"engine":"   "}',
          'null_value': '{"engine":null}',
          'int_value': '{"engine":123}',
          'bool_value': '{"engine":true}',
          'array_value': '{"engine":["zlibrary"]}',
          'object_value': '{"engine":{"name":"zlibrary"}}',
          'other_engine': '{"engine":"rest"}',
          'similar_engine': '{"engine":"zlibrary_v2"}',
          'malformed_json': '{not valid json',
          'json_array_root': '["zlibrary"]',
        };

        for (final entry in nonZlibRuleVariants.entries) {
          // Even on an allowlisted apex domain + /eapi/book/search template!
          final src = _customSource(
            id: 'optout_${entry.key}',
            baseUrl: 'https://z-lib.org',
            searchUrlTemplate: 'https://z-lib.org/eapi/book/search?q={query}',
            ruleJson: entry.value,
            user: 'reader',
            pass: 'pw',
          );

          expect(
            SourceAuthPolicy.detectSpecialEngine(src),
            isNull,
            reason: 'ruleJson=${entry.value} must NOT trigger legacy routing',
          );
          expect(SourceAuthPolicy.isZLibrarySource(src), isFalse);
          expect(SourceAuthPolicy.allowsBasicAuth(src), isTrue);

          final requests = <http.Request>[];
          final svc = BookSourceService(
            client: MockClient((r) async {
              requests.add(r);
              return http.Response(
                jsonEncode({
                  'results': [
                    {
                      'title': 'Ordinary ${entry.key}',
                      'author': 'Author',
                      'download_url': 'https://z-lib.org/dl/1.epub',
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }),
          );

          final books = await svc.searchOrBrowse(src, query: 'dune');
          expect(books.length, 1);
          expect(books.single.title, 'Ordinary ${entry.key}');
          // Exact single GET with ordinary query parameter & Basic Auth; ZERO POSTs!
          expect(requests.length, 1, reason: 'variant=${entry.key}');
          expect(requests.single.method, 'GET');
          expect(requests.single.url.path, '/eapi/book/search');
          expect(requests.single.url.queryParameters['q'], 'dune');
          expect(requests.single.headers['Authorization'], startsWith('Basic '));
        }
      },
    );

    test(
      'legacy heuristic (engine key absent) allows apex & single-label direct subdomain ONLY; rejects multi-level subdomain, lookalike host, HTTP, cross-port, protocol-relative, and query/path tricks',
      () async {
        // Positive legacy cases (engine key genuinely absent):
        final positiveCases = <({String label, BookSource source})>[
          (
            label: 'apex_empty_rule',
            source: _customSource(
              id: 'pos_apex',
              baseUrl: 'https://z-lib.org',
              searchUrlTemplate: 'https://z-lib.org/eapi/book/search',
              ruleJson: '',
              cookie: 'remix_userid=1; remix_userkey=ok',
            ),
          ),
          (
            label: 'single_label_sub_no_engine_key',
            source: _customSource(
              id: 'pos_sub',
              baseUrl: 'https://zh.z-lib.org',
              searchUrlTemplate: '/eapi/book/search',
              ruleJson: '{"searchPath":"/eapi/book/search"}',
              cookie: 'remix_userid=1; remix_userkey=ok',
            ),
          ),
          (
            label: 'explicit_engine_any_https_host',
            source: _customSource(
              id: 'pos_explicit',
              baseUrl: 'https://mirror.example.invalid',
              searchUrlTemplate: '/eapi/book/search',
              ruleJson: '{"engine":"zlibrary"}',
              cookie: 'remix_userid=1; remix_userkey=ok',
            ),
          ),
        ];

        for (final tc in positiveCases) {
          expect(
            SourceAuthPolicy.detectSpecialEngine(tc.source),
            SpecialSourceEngine.zlibrary,
            reason: tc.label,
          );
          expect(SourceAuthPolicy.allowsBasicAuth(tc.source), isFalse);

          final requests = <http.Request>[];
          final svc = BookSourceService(
            client: MockClient((r) async {
              requests.add(r);
              return http.Response(
                jsonEncode({
                  'success': 1,
                  'books': [
                    {
                      'id': '1',
                      'hash': 'h1',
                      'title': 'ZLib ${tc.label}',
                      'author': 'Auth',
                      'extension': 'epub',
                      'href': '/book/1/h1/b.html',
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }),
          );
          final res = await svc.searchOrBrowse(tc.source, query: 'space');
          expect(res.single.title, 'ZLib ${tc.label}');
          expect(requests.single.method, 'POST', reason: tc.label);
        }

        // Negative cases that MUST stay ordinary customJson GET:
        final negativeCases = <({String label, BookSource source})>[
          (
            label: 'multi_level_subdomain',
            source: _customSource(
              id: 'neg_multi_sub',
              baseUrl: 'https://a.b.z-lib.org',
              searchUrlTemplate: 'https://a.b.z-lib.org/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'deep_multi_level_subdomain',
            source: _customSource(
              id: 'neg_deep_sub',
              baseUrl: 'https://x.y.z.z-library.sk',
              searchUrlTemplate: '/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'lookalike_hyphen_host',
            source: _customSource(
              id: 'neg_lookalike_hyphen',
              baseUrl: 'https://fake-z-lib.org',
              searchUrlTemplate: 'https://fake-z-lib.org/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'lookalike_suffix_host',
            source: _customSource(
              id: 'neg_lookalike_suffix',
              baseUrl: 'https://z-lib.org.evil.invalid',
              searchUrlTemplate: 'https://z-lib.org.evil.invalid/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'http_legacy_host',
            source: _customSource(
              id: 'neg_http',
              baseUrl: 'http://z-lib.org',
              searchUrlTemplate: 'http://z-lib.org/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'cross_port_search_template',
            source: _customSource(
              id: 'neg_cross_port',
              baseUrl: 'https://z-lib.org',
              searchUrlTemplate: 'https://z-lib.org:8443/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'cross_origin_search_template',
            source: _customSource(
              id: 'neg_cross_origin',
              baseUrl: 'https://z-lib.org',
              searchUrlTemplate: 'https://other.invalid/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'protocol_relative_search_template',
            source: _customSource(
              id: 'neg_proto_rel',
              baseUrl: 'https://z-lib.org',
              searchUrlTemplate: '//z-lib.org/eapi/book/search?q={query}',
            ),
          ),
          (
            label: 'eapi_only_in_query_string',
            source: _customSource(
              id: 'neg_query_text',
              baseUrl: 'https://z-lib.org',
              searchUrlTemplate: 'https://z-lib.org/api/v1?ref=/eapi/book/search&q={query}',
            ),
          ),
          (
            label: 'non_custom_json_type',
            source: _customSource(
              id: 'neg_opds',
              type: BookSourceType.opds,
              baseUrl: 'https://z-lib.org',
              searchUrlTemplate: 'https://z-lib.org/eapi/book/search?q={query}',
              ruleJson: '{"engine":"zlibrary"}',
            ),
          ),
        ];

        for (final tc in negativeCases) {
          expect(
            SourceAuthPolicy.detectSpecialEngine(tc.source),
            isNull,
            reason: tc.label,
          );
          if (tc.source.type == BookSourceType.customJson &&
              !tc.source.searchUrlTemplate.startsWith('//')) {
            final requests = <http.Request>[];
            final svc = BookSourceService(
              client: MockClient((r) async {
                requests.add(r);
                return http.Response(
                  jsonEncode({
                    'results': [
                      {
                        'title': 'Ordinary ${tc.label}',
                        'author': 'Auth',
                        'download_url': '${tc.source.baseUrl}/b.epub',
                      },
                    ],
                  }),
                  200,
                  headers: {'content-type': 'application/json'},
                );
              }),
            );
            final res = await svc.searchOrBrowse(tc.source, query: 'hello');
            expect(res.single.title, 'Ordinary ${tc.label}');
            expect(requests.length, 1, reason: tc.label);
            expect(requests.single.method, 'GET', reason: tc.label);
          }
        }
      },
    );
  });
}
