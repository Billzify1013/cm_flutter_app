import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../config/app_config.dart';
import 'package:shared_preferences/shared_preferences.dart';


// ===================================================================
//  Billzify API service
//  - Django se baat (dio)
//  - Login token reliable storage me (encryptedSharedPreferences)
//  - Har authed request me token automatic + 401 pe auto-refresh
//  - DAILY SESSION: roz raat 12 baje (midnight) auto-logout
// ===================================================================

class ApiService {
  ApiService._internal() {
    _dio = Dio(BaseOptions(
      baseUrl: AppConfig.baseUrl,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 15),
      headers: {'Content-Type': 'application/json'},
    ));

    _rawDio = Dio(BaseOptions(
      baseUrl: AppConfig.baseUrl,
      headers: {'Content-Type': 'application/json'},
    ));

    _dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) async {
        // FIX 1: Login jaisi auth call par purana token MAT bhejo.
        // Django expired token header me dekhte hi 401 de deta hai,
        // password sahi hone par bhi. (verified: code "token_not_valid")
        if (options.extra[_noAuthFlag] == true) {
          handler.next(options);
          return;
        }
        final token = await getAccessToken();
        if (token != null && token.isNotEmpty) {
          options.headers['Authorization'] = 'Bearer $token';
        }
        handler.next(options);
      },
      onError: (e, handler) async {
        // FIX 2: Login ke 401 par refresh mat chalao.
        final isAuthCall = e.requestOptions.extra[_noAuthFlag] == true;
        if (e.response?.statusCode == 401 && !isAuthCall) {
          final r = await _tryRefresh();
          if (r.access != null) {
            final req = e.requestOptions;
            req.headers['Authorization'] = 'Bearer ${r.access}';
            try {
              final clone = await _dio.fetch(req);
              return handler.resolve(clone);
            } catch (_) {
              return handler.next(e);
            }
          } else if (r.rejected) {
            // Server ne refresh token ko REJECT kiya -> session sach me dead.
            // Mara hua token hata do, warna har agli call (login bhi) fail hoti rahegi.
            // Note: timeout / no internet / 500 par rejected=false rehta hai,
            // to us case me kuch nahi hatega.
            await clearTokens();
          }
        }
        handler.next(e);
      },
    ));
  }

  // Auth calls ko mark karne ke liye (login). Path string par depend nahi.
  static const String _noAuthFlag = 'bz_no_auth';

  Future<List<int>> getBytes(String path, {Map<String, dynamic>? query}) async {
    final res = await _dio.get(
      path,
      queryParameters: query,
      options: Options(responseType: ResponseType.bytes),
    );
    return res.data as List<int>;
  }

  static final ApiService instance = ApiService._internal();
  late final Dio _dio;
  late final Dio _rawDio;

  final FlutterSecureStorage _storage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  // ---------------- Token storage ----------------
  Future<void> saveTokens({
    required String access,
    required String refresh,
    required int userId,
    bool isSubuser = false,
  }) async {
    await _storage.write(key: 'access', value: access);
    await _storage.write(key: 'refresh', value: refresh);
    await _storage.write(key: 'user_id', value: userId.toString());
    await _storage.write(key: 'is_subuser', value: isSubuser.toString());
    // Aaj raat 12 baje (next midnight) ki expiry save karo
    final now = DateTime.now();
    final nextMidnight = DateTime(now.year, now.month, now.day + 1);
    await _storage.write(
        key: 'session_expiry', value: nextMidnight.toIso8601String());
  }

  Future<bool> isSubuser() async {
    final val = await _storage.read(key: 'is_subuser');
    return val == 'true';
  }

  Future<String?> getAccessToken() => _storage.read(key: 'access');
  Future<String?> getUserId() => _storage.read(key: 'user_id');

  // FIX 3: deleteAll() poora secure storage box wipe karta tha (doosra
  // data bhi). Ab sirf apni hi keys hatti hain. Behaviour wahi.
  Future<void> clearTokens() async {
    await _storage.delete(key: 'access');
    await _storage.delete(key: 'refresh');
    await _storage.delete(key: 'user_id');
    await _storage.delete(key: 'is_subuser');
    await _storage.delete(key: 'session_expiry');
  }

  // Session khatam? (roz raat 12 baje ke baad)
  Future<bool> isSessionExpired() async {
    final exp = await _storage.read(key: 'session_expiry');
    if (exp == null) return true;
    final expiry = DateTime.tryParse(exp);
    if (expiry == null) return true;
    return DateTime.now().isAfter(expiry);
  }

  Future<bool> isLoggedIn() async {
    final t = await getAccessToken();
    if (t == null || t.isEmpty) return false;
    // Raat 12 baje ke baad -> session khatam, logout
    if (await isSessionExpired()) {
      await clearTokens();
      return false;
    }
    return true;
  }

  /// access  = naya access token, ya null
  /// rejected = server ne refresh token ko saaf reject kiya (400/401).
  ///            Network / timeout / 500 par ye false rehta hai.
  Future<({String? access, bool rejected})> _tryRefresh() async {
    try {
      final refresh = await _storage.read(key: 'refresh');
      if (refresh == null || refresh.isEmpty) {
        return (access: null, rejected: true);
      }
      final res = await _rawDio
          .post(AppConfig.tokenRefresh, data: {'refresh': refresh});
      final newAccess = res.data['access'] as String?;
      if (newAccess != null) {
        await _storage.write(key: 'access', value: newAccess);
        return (access: newAccess, rejected: false);
      }
      return (access: null, rejected: true);
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      return (access: null, rejected: code == 400 || code == 401);
    } catch (_) {
      return (access: null, rejected: false);
    }
  }

  // ---------------- Auth ----------------
  Future<Response> login(String username, String password) async {
    final res = await _dio.post(
      AppConfig.login,
      data: {
        'username': username,
        'password': password,
      },
      // FIX 1: is request par purana Authorization header mat lagao
      options: Options(extra: {_noAuthFlag: true}),
    );
    final data = res.data as Map<String, dynamic>;
    await saveTokens(
      access: data['access'] as String,
      refresh: data['refresh'] as String,
      userId: data['user_id'] as int,
      isSubuser: data['is_subuser'] == true,
    );
    return res;
  }

  Future<void> saveHotelName(String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('hotel_name', name);
    print('SAVED HOTEL NAME: $name');  // ✅ DEBUG
  }

  Future<String?> getHotelName() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString('hotel_name');
    print('RETRIEVED HOTEL NAME: $name');  // ✅ DEBUG
    return name;
  }

  // ---------------- Generic helpers ----------------
  Future<Response> postData(String path, Map<String, dynamic> body) {
    return _dio.post(path, data: body);
  }

  Future<Response> getData(String path, {Map<String, dynamic>? query}) {
    return _dio.get(path, queryParameters: query);
  }

  Future<Response> postFormData(String path, FormData formData) {
    return _dio.post(path, data: formData);
  }

  Future<void> downloadFile(String path, String savePath,
      {Map<String, dynamic>? data}) async {
    await _dio.download(
      path, savePath,
      data: data,
      options: Options(method: 'POST', responseType: ResponseType.bytes),
    );
  }
}