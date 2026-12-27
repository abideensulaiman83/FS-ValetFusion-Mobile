import 'device_identity.dart';
import 'delivery_tracker.dart';
import '../config/environment.dart';
import 'supervisor_tracker.dart';
import 'notification_service.dart';
import 'dart:convert';
import 'dart:developer' as developer;
import 'package:http/http.dart' as http;
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'inbox_service.dart';
import 'plan_service.dart';
import 'secure_store.dart';
import '../theme/app_theme.dart';
import '../components/engagement/engagement_scope.dart' show EngagementCoordinator;

class PublicCompanyOption {
  final String code;
  final String name;
  final double? pickupLat;
  final double? pickupLng;

  PublicCompanyOption({required this.code, required this.name, this.pickupLat, this.pickupLng});

  factory PublicCompanyOption.fromJson(Map<String, dynamic> json) {
    return PublicCompanyOption(
      code: json['code'] ?? '',
      name: json['name'] ?? '',
      pickupLat: (json['pickupLat'] as num?)?.toDouble(),
      pickupLng: (json['pickupLng'] as num?)?.toDouble(),
    );
  }
}

class UserDto {
  final int id;
  final String username;
  final String email;
  final String firstName;
  final String lastName;
  final List<String> roles;
  final int locationId;
  final String locationCode;
  final String locationName;
  final int tenantId;
  final String tenantCode;
  // Venue branding (plan B2): accent colour and logo URL (relative to the API base).
  final String? accentColor;
  final String? logoUrl;

  UserDto({
    required this.id,
    required this.username,
    required this.email,
    required this.firstName,
    required this.lastName,
    required this.roles,
    required this.locationId,
    required this.locationCode,
    required this.locationName,
    required this.tenantId,
    required this.tenantCode,
    this.accentColor,
    this.logoUrl,
  });

  factory UserDto.fromJson(Map<String, dynamic> json) {
    return UserDto(
      id: json['id'] ?? 0,
      username: json['username'] ?? '',
      email: json['email'] ?? '',
      firstName: json['firstName'] ?? '',
      lastName: json['lastName'] ?? '',
      roles: List<String>.from(json['roles'] ?? []),
      locationId: json['locationId'] ?? 0,
      locationCode: json['locationCode'] ?? '',
      locationName: json['locationName'] ?? '',
      tenantId: json['tenantId'] ?? 0,
      tenantCode: json['tenantCode'] ?? '',
      accentColor: json['accentColor'] as String?,
      logoUrl: json['logoUrl'] as String?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'username': username,
      'email': email,
      'firstName': firstName,
      'lastName': lastName,
      'roles': roles,
      'locationId': locationId,
      'locationCode': locationCode,
      'locationName': locationName,
      'tenantId': tenantId,
      'tenantCode': tenantCode,
      'accentColor': accentColor,
      'logoUrl': logoUrl,
    };
  }
}

class LocationDto {
  final int id;
  final String code;
  final String name;
  final String tenantCode;
  final bool defaultForUser;

  LocationDto({
    required this.id,
    required this.code,
    required this.name,
    required this.tenantCode,
    required this.defaultForUser,
  });

  factory LocationDto.fromJson(Map<String, dynamic> json) {
    return LocationDto(
      id: json['id'] ?? 0,
      code: json['code'] ?? '',
      name: json['name'] ?? '',
      tenantCode: json['tenantCode'] ?? '',
      defaultForUser: json['defaultForUser'] ?? false,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'code': code,
      'name': name,
      'tenantCode': tenantCode,
      'defaultForUser': defaultForUser,
    };
  }
}

class LoginResponse {
  final String accessToken;
  final String refreshToken;
  final String tokenType;
  final int expiresIn;
  // true = credentials accepted but the user must set their own password first; accessToken is
  // then a 10-minute token valid only for /auth/change-password (plan B1).
  final bool passwordChangeRequired;
  final UserDto user;
  final List<LocationDto>? locations;

  LoginResponse({
    required this.accessToken,
    required this.refreshToken,
    required this.tokenType,
    required this.expiresIn,
    this.passwordChangeRequired = false,
    required this.user,
    this.locations,
  });

  factory LoginResponse.fromJson(Map<String, dynamic> json) {
    return LoginResponse(
      accessToken: json['accessToken'] ?? '',
      refreshToken: json['refreshToken'] ?? '',
      tokenType: json['tokenType'] ?? 'Bearer',
      expiresIn: json['expiresIn'] ?? 0,
      passwordChangeRequired: json['passwordChangeRequired'] == true,
      user: UserDto.fromJson(json['user'] ?? {}),
      locations: json['locations'] != null
          ? (json['locations'] as List)
          .map((loc) => LocationDto.fromJson(loc))
          .toList()
          : null,
    );
  }
}

class AuthenticationService {
  // Production or staging host, decided at build time (lib/config/environment.dart).
  static const String apiBaseUrl = Environment.apiBaseUrl;

  static const Duration timeout = Duration(seconds: 30);

  // Storage keys
  static const String tokenKey = 'vf_token';
  static const String userKey = 'vf_user';
  static const String locationKey = 'vf_location';
  static const String pendingUserKey = 'vf_pending_user';
  static const String pendingLocationsKey = 'vf_pending_locations';
  // Staff (driver, lobby, key controller, admin) keep the original keys; customers get their own,
  // so one phone can remember a staff login and a customer login side by side without either
  // "Remember me" overwriting the other.
  static const String rememberedUsernameKey = 'vf_remembered_username';
  static const String rememberedPasswordKey = 'vf_remembered_password';
  static const String customerRememberedUsernameKey = 'vf_customer_remembered_username';
  static const String customerRememberedPasswordKey = 'vf_customer_remembered_password';

  static String _userKeyFor(bool customer) => customer ? customerRememberedUsernameKey : rememberedUsernameKey;
  static String _passKeyFor(bool customer) => customer ? customerRememberedPasswordKey : rememberedPasswordKey;
  static String _biometricKeyFor(bool customer) => customer ? customerBiometricEnabledKey : biometricEnabledKey;

  // Before the split both screens shared the staff keys. A saved username that's a phone number
  // is a customer's (staff sign in with a username), so move it - and its biometric opt-in - to
  // the customer slot once, instead of pre-filling it on the staff screen.
  static final RegExp _phoneLike = RegExp(r'^\+?\d{7,15}$');
  Future<void> _migrateSharedSlot(SharedPreferences prefs) async {
    final legacyUser = prefs.getString(rememberedUsernameKey);
    if (legacyUser == null || !_phoneLike.hasMatch(legacyUser.trim())) return;
    if (prefs.getString(customerRememberedUsernameKey) == null) {
      await prefs.setString(customerRememberedUsernameKey, legacyUser);
      final legacyPass = await SecureStore.read(rememberedPasswordKey);
      if (legacyPass != null) await SecureStore.write(customerRememberedPasswordKey, legacyPass);
      await prefs.setBool(customerBiometricEnabledKey, prefs.getBool(biometricEnabledKey) ?? false);
    }
    await prefs.remove(rememberedUsernameKey);
    await SecureStore.delete(rememberedPasswordKey);
    await prefs.remove(biometricEnabledKey);
  }

  // "Remember me" on the login form itself - separate from staying logged in across app
  // restarts (see SplashPage, which checks the saved token/session). This just pre-fills the
  // username/password fields next time, for after an explicit logout. The username is plain
  // SharedPreferences; the password goes in the platform keystore (SecureStore).
  Future<void> saveRememberedCredentials(String username, String password, {bool customer = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await _migrateSharedSlot(prefs);
    await prefs.setString(_userKeyFor(customer), username);
    await SecureStore.write(_passKeyFor(customer), password);
  }

  Future<Map<String, String>?> getRememberedCredentials({bool customer = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await _migrateSharedSlot(prefs);
    final username = prefs.getString(_userKeyFor(customer));
    final password = await SecureStore.read(_passKeyFor(customer));
    if (username == null || password == null) return null;
    return {'username': username, 'password': password};
  }

  Future<void> clearRememberedCredentials({bool customer = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_userKeyFor(customer));
    await SecureStore.delete(_passKeyFor(customer));
    await prefs.remove(_biometricKeyFor(customer));
  }

  // Biometric sign-in: an opt-in shortcut over "Remember me" above, not a separate credential
  // store - Face ID/fingerprint just unlocks the same remembered username/password and submits
  // them, the same as if the user had typed them in. So this only ever makes sense (and only
  // ever gets offered) once remembered credentials already exist. Tracked per slot, so turning
  // it on for the customer login doesn't also sign the phone into the staff account.
  static const String biometricEnabledKey = 'vf_biometric_enabled';
  static const String customerBiometricEnabledKey = 'vf_customer_biometric_enabled';
  final LocalAuthentication _localAuth = LocalAuthentication();

  Future<bool> isBiometricEnabled({bool customer = false}) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_biometricKeyFor(customer)) ?? false;
  }

  Future<void> setBiometricEnabled(bool enabled, {bool customer = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_biometricKeyFor(customer), enabled);
  }

  /// Whether this device can actually prompt for Face ID/fingerprint right now - has the
  /// hardware, and the user has actually enrolled a face/fingerprint with the OS. Checked fresh
  /// each time rather than cached, since enrollment can change (e.g. fingerprints cleared) after
  /// the app was first opened.
  Future<bool> isBiometricAvailable() async {
    try {
      final supported = await _localAuth.isDeviceSupported();
      final canCheck = await _localAuth.canCheckBiometrics;
      if (!supported || !canCheck) return false;
      final available = await _localAuth.getAvailableBiometrics();
      return available.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Returns true only on a genuine successful Face ID/fingerprint match - false for a user
  /// cancel, a lockout, or any plugin error, so callers can treat "not authenticated" uniformly
  /// without needing to inspect the failure reason.
  Future<bool> authenticateWithBiometrics({String reason = 'Sign in to Valet Fusion'}) async {
    try {
      return await _localAuth.authenticate(
        localizedReason: reason,
        // local_auth 3: flat parameters; persistAcrossBackgrounding replaces stickyAuth.
        biometricOnly: true,
        persistAcrossBackgrounding: true,
      );
    } catch (_) {
      return false;
    }
  }

  /// Login API - Authenticates user and returns token + user info
  Future<LoginResponse> loginApi({
    required String username,
    required String password,
    String? locationCode,
  }) async {
    developer.log('api call start');
    developer.log(' HTTP request to: $apiBaseUrl/auth/login');

    // Log request details
    developer.log(' Request Headers:');
    developer.log(' Content-Type: application/json');
    developer.log(' Accept: application/json');

    developer.log('Request Body (payload):');
    developer.log('{');
    developer.log('"username": "$username",');
    developer.log('"password": "******** (${password.length} characters)",');
    if (locationCode != null) {
      developer.log('"locationCode": "$locationCode",');
    }
    developer.log('}');
    developer.log(' Request Timestamp: ${DateTime.now().toIso8601String()}');
    developer.log('Timeout: $timeout');

    try {
      final url = Uri.parse('$apiBaseUrl/auth/login');

      final payload = {
        'username': username,
        'password': password,
        'locationCode': ?locationCode,
        'deviceId': await DeviceIdentity.instance.id(),
        'deviceName': DeviceIdentity.name(),
      };

      final response = await http
          .post(
        url,
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode(payload),
      )
          .timeout(timeout);

      // Log response details
      developer.log(' RESPONSE');
      developer.log('Status Code: ${response.statusCode}');
      developer.log('Headers:');
      response.headers.forEach((key, value) {
        developer.log('   $key: $value');
      });


      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        if (data['accessToken'] == null) {
          developer.log(' ERROR: Invalid response format - missing accessToken');
          throw Exception('Invalid response format from server');
        }

        // Parse the response
        final loginResponse = LoginResponse.fromJson(data);

        // Log successful response details
        

        if (loginResponse.locations != null && loginResponse.locations!.isNotEmpty) {
          developer.log(' Available Locations (${loginResponse.locations!.length}):');
          for (var loc in loginResponse.locations!) {
            developer.log('   - ${loc.name} (ID: ${loc.id}, Code: ${loc.code})');
          }
        } else {
          developer.log(' No additional locations available');
        }

        developer.log(' ========== API CALL END ==========');
        return loginResponse;
      } else {
        // Log error response
        developer.log(' ========== API ERROR ==========');
        developer.log(' HTTP Error ${response.statusCode}');

        // Invalid credentials come back as 400/401 with a JSON {"message": "..."} body - that
        // message ("Invalid username or password") is what should reach the user, not a generic
        // "status 400" popup. Parsing is separated from the throw below so a *parse* failure
        // (e.g. an HTML error page instead of JSON) doesn't also swallow a *successfully parsed*
        // server message - a bug that was previously catching its own deliberate throw.
        String errorMessage = 'Login failed with status ${response.statusCode}';
        try {
          final errorData = jsonDecode(response.body);
          developer.log(' Error Body: ${jsonEncode(errorData)}');
          if (errorData['message'] != null) {
            errorMessage = errorData['message'];
          } else if (errorData['error'] != null) {
            errorMessage = errorData['error'];
          }
        } catch (_) {
          developer.log(' Raw Error Response: ${response.body}');
        }
        developer.log(' Error Message: $errorMessage');
        developer.log(' ========== ERROR END ==========');
        final refusal = loginRefusalFor(response.statusCode, errorMessage);
        if (refusal != null) throw LoginRefusedException(refusal, errorMessage);
        throw Exception(errorMessage);
      }
    } on http.ClientException catch (e) {
      developer.log(' ========== NETWORK ERROR ==========');
      developer.log(' Network/Connection Error: $e');
      developer.log(' Please check your internet connection');
      developer.log(' ========== ERROR END ==========');
      throw Exception('Network error: Please check your internet connection');
    } on FormatException catch (e) {
      developer.log(' ========== JSON PARSE ERROR ==========');
      developer.log(' JSON Parse Error: $e');
      developer.log(' Invalid JSON response from server');
      developer.log(' ========== ERROR END ==========');
      throw Exception('Server response format error');
    } on Exception catch (e) {
      developer.log(' ========== UNEXPECTED ERROR ==========');
      developer.log(' Exception: $e');
      developer.log(' ========== ERROR END ==========');
      rethrow;
    }
  }

  /// Active companies for the sign-up screen's "Select your property" dropdown - no auth needed.
  Future<List<PublicCompanyOption>> fetchPublicCompanies() async {
    final url = Uri.parse('$apiBaseUrl/public/companies');
    final response = await http.get(url).timeout(timeout);
    if (response.statusCode != 200) {
      throw Exception('Could not load the property list - please try again.');
    }
    final list = jsonDecode(response.body) as List;
    return list.map((e) => PublicCompanyOption.fromJson(e as Map<String, dynamic>)).toList();
  }

  /// Requests a password reset code by email - same for every role (Driver, Customer, staff, all
  /// share the same CentralUser/email login). Backend responds identically whether or not the
  /// email is registered, so there's nothing to distinguish here either.
  Future<void> requestPasswordReset(String email) async {
    final url = Uri.parse('$apiBaseUrl/auth/forgot-password');
    final response = await http
        .post(url, headers: {'Content-Type': 'application/json'}, body: jsonEncode({'email': email}))
        .timeout(timeout);
    if (response.statusCode != 200) {
      throw Exception(_extractError(response));
    }
  }

  /// Completes the reset with the emailed code + a new password.
  Future<void> resetPassword({required String code, required String newPassword}) async {
    final url = Uri.parse('$apiBaseUrl/auth/reset-password');
    final response = await http
        .post(
          url,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'code': code, 'newPassword': newPassword}),
        )
        .timeout(timeout);
    if (response.statusCode != 200) {
      throw Exception(_extractError(response));
    }
  }

  /// First-login password change (plan B1): [token] is the restricted token from a login that
  /// returned passwordChangeRequired. Returns the full login response to continue with.
  Future<LoginResponse> changePassword({
    required String token,
    required String currentPassword,
    required String newPassword,
  }) async {
    final url = Uri.parse('$apiBaseUrl/auth/change-password');
    final response = await http
        .post(
          url,
          headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'},
          body: jsonEncode({'currentPassword': currentPassword, 'newPassword': newPassword}),
        )
        .timeout(timeout);
    if (response.statusCode == 401) {
      throw Exception('Your 10 minutes are up - sign in again to set your password.');
    }
    if (response.statusCode != 200) {
      throw Exception(_extractError(response));
    }
    return LoginResponse.fromJson(jsonDecode(response.body));
  }

  String _extractError(http.Response response) {
    try {
      final data = jsonDecode(response.body);
      return data['message'] ?? 'Request failed (${response.statusCode})';
    } catch (_) {
      return 'Request failed (${response.statusCode})';
    }
  }

  /// Guest self-registration - creates a CUSTOMER-role account scoped to one property (found by
  /// its company code) and logs them straight in. Mirrors /auth/login's response shape exactly,
  /// since the backend just calls the same authenticate() internally after creating the account.
  Future<LoginResponse> registerCustomer({
    required String companyCode,
    required String mobile,
    required String password,
    String? firstName,
    String? lastName,
    String? email,
  }) async {
    try {
      final url = Uri.parse('$apiBaseUrl/auth/customer/register');
      final response = await http
          .post(
        url,
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode({
          'companyCode': companyCode,
          'mobile': mobile,
          'password': password,
          'firstName': ?firstName,
          'lastName': ?lastName,
          'email': ?email,
        }),
      )
          .timeout(timeout);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data['accessToken'] == null) {
          throw Exception('Invalid response format from server');
        }
        return LoginResponse.fromJson(data);
      } else {
        // Same fix as loginApi: extract the message without the parse attempt's own catch
        // swallowing a successfully-parsed one.
        String errorMessage = 'Registration failed with status ${response.statusCode}';
        try {
          final errorData = jsonDecode(response.body);
          if (errorData['message'] != null) {
            errorMessage = errorData['message'];
          }
        } catch (_) {
          // Body wasn't valid JSON - keep the generic status-based message.
        }
        throw Exception(errorMessage);
      }
    } on http.ClientException {
      throw Exception('Network error: Please check your internet connection');
    }
  }

  Future<List<LocationDto>> fetchActiveLocations() async {
    try {
      final token = await SecureStore.token();

      final url = Uri.parse('$apiBaseUrl/master-locations/status/ACTIVE');

      developer.log(' Fetching active locations from: ${url.path}');

      final response = await http
          .get(
        url,
        headers: {
          'Content-Type': 'application/json',
          if (token != null) 'Authorization': 'Bearer $token',
        },
      )
          .timeout(timeout);

      developer.log(' Locations API Response: ${response.statusCode}');

      if (response.statusCode == 200) {
        final List<dynamic> data = jsonDecode(response.body);
        final locations = data.map((loc) => LocationDto.fromJson(loc)).toList();
        developer.log(' Found ${locations.length} active locations');
        return locations;
      } else {
        throw Exception('Failed to fetch locations: ${response.statusCode}');
      }
    } catch (e) {
      developer.log(' Fetch Locations Error: $e');
      throw Exception(e.toString());
    }
  }

  Future<LoginResponse> selectLocationApi({
    required int locationId,
  }) async {
    try {
      final token = await SecureStore.token();

      final url = Uri.parse('$apiBaseUrl/auth/select-location');

      final payload = {'locationId': locationId};

      developer.log(' Selecting location ID: $locationId');

      final response = await http
          .post(
        url,
        headers: {
          'Content-Type': 'application/json',
          if (token != null) 'Authorization': 'Bearer $token',
        },
        body: jsonEncode(payload),
      )
          .timeout(timeout);

      developer.log(' Location select response: ${response.statusCode}');

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        if (data['accessToken'] == null) {
          throw Exception('Invalid response format from server');
        }

        return LoginResponse.fromJson(data);
      } else {
        final error = jsonDecode(response.body);
        throw Exception(error['message'] ?? 'Location selection failed');
      }
    } catch (e) {
      developer.log(' Select Location Error: $e');
      throw Exception(e.toString());
    }
  }

  /// Where a signed-in user lands. SECURITY (the client's car-park staff) only sets up the
  /// valet parking slots, so they go straight to Parking Setup. An outlet login (SHOP_VALIDATOR)
  /// without a desk/admin role validates tickets and requests cars on its own screen.
  static String homeRouteFor(List<String> roles) {
    if (roles.contains('SUPER_ADMIN') || roles.contains('LOCATION_ADMIN')) return '/admin/home';
    if (roles.contains('CUSTOMER')) return '/customer/home';
    if (roles.contains('SUPERVISOR')) return '/supervisor/home';
    const deskRoles = ['DRIVER', 'GATE_SCANNER', 'KEY_CONTROLLER', 'LOBBY', 'VALET_STAFF'];
    if (roles.contains('SECURITY') && !roles.any(deskRoles.contains)) return '/security/parking';
    if (roles.any(deskRoles.contains)) return '/dashboard';
    if (roles.contains('SHOP_VALIDATOR')) return '/shop/home';
    // Operations head, report viewer, partner admin: their work is on the web.
    if (roles.isNotEmpty) return '/web-console';
    return '/';
  }

  /// Supervisors can belong to an operator group with no company (tenant) and no location: they
  /// must not be turned away for "no location", and tenant endpoints (plan, desk settings, ...)
  /// are not called for them. A supervisor who also has a company role keeps the normal path.
  static bool isTenantlessSupervisor(List<String> roles, int tenantId) {
    if (!roles.contains('SUPERVISOR')) return false;
    return tenantId == 0 || roles.every((r) => r == 'SUPERVISOR');
  }

  /// Staff whose company plan is worth loading (Premium stars) - not guests, not tenantless supervisors.
  static bool loadsCompanyPlan(List<String> roles, int tenantId) =>
      !roles.contains('CUSTOMER') && !isTenantlessSupervisor(roles, tenantId);

  Future<void> logoutApi() async {
    // Stop delivery GPS/reminders and detach this phone from push before the token goes.
    await DeliveryTracker.instance.stop();
    await SupervisorTracker.instance.stop();
    await NotificationService.instance.unregisterDevice();
    // The next sign-in is a new session for What's New and the rating prompt.
    EngagementCoordinator.instance.reset();
    try {
      final token = await SecureStore.token();

      if (token != null) {
        final url = Uri.parse('$apiBaseUrl/auth/logout');

        developer.log(' Logging out user...');

        final refresh = await SecureStore.refreshToken();
        await http.post(
          url,
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $token',
          },
          body: jsonEncode({'refreshToken': refresh}),
        ).timeout(timeout);

        developer.log(' Logout API call successful');
      } else {
        developer.log(' No token found, skipping logout API call');
      }
    } catch (e) {
      developer.log(' Logout API error (continuing with local cleanup): $e');
    } finally {
      await clearStorage();
      developer.log(' Storage cleared successfully');
    }
  }

  /// Customer deletes their own account (store requirement). The password is re-checked on the
  /// server. On success everything this phone kept for that account is cleared too: the session,
  /// the saved customer login and its fingerprint opt-in, and the push registration. Throws with
  /// the server's message on a wrong password or network failure.
  Future<void> deleteMyAccount(String password) async {
    final token = await SecureStore.token();
    final response = await http
        .post(
          Uri.parse('$apiBaseUrl/account/delete'),
          headers: {
            'Content-Type': 'application/json',
            if (token != null) 'Authorization': 'Bearer $token',
          },
          body: jsonEncode({'password': password}),
        )
        .timeout(timeout);
    if (response.statusCode != 200) {
      String message = 'We couldn\'t delete your account right now. Please try again.';
      try {
        message = (jsonDecode(response.body) as Map<String, dynamic>)['message'] as String? ?? message;
      } catch (_) {}
      throw Exception(message);
    }
    // Server already dropped this phone's push token with the account.
    await DeliveryTracker.instance.stop();
    await SupervisorTracker.instance.stop();
    await clearRememberedCredentials(customer: true);
    await clearStorage();
  }

  Future<void> clearStorage() async {
    BrandController.clear();
    PlanController.instance.clear();
    InboxController.instance.clear();
    final prefs = await SharedPreferences.getInstance();
    await SecureStore.clearToken();
    await prefs.remove(userKey);
    await prefs.remove(locationKey);
    await prefs.remove(pendingUserKey);
    await prefs.remove(pendingLocationsKey);
    developer.log(' All storage keys cleared');
  }

  /// Check if user is authenticated
  Future<bool> isAuthenticated() async {
    final prefs = await SharedPreferences.getInstance();
    final token = await SecureStore.token();
    final user = prefs.getString(userKey);

    final isAuth = token != null && user != null;
    developer.log(' Authentication check: $isAuth');
    return isAuth;
  }

  /// Get current user
  Future<UserDto?> getCurrentUser() async {
    final prefs = await SharedPreferences.getInstance();
    final userStr = prefs.getString(userKey);

    if (userStr == null) {
      developer.log(' No user found in storage');
      return null;
    }

    try {
      final userJson = jsonDecode(userStr);
      final user = UserDto.fromJson(userJson);
      developer.log(' Retrieved user from storage: ${user.username}');
      return user;
    } catch (e) {
      developer.log(' Error parsing user from storage: $e');
      return null;
    }
  }

  Future<LocationDto?> getCurrentLocation() async {
    final prefs = await SharedPreferences.getInstance();
    final locationStr = prefs.getString(locationKey);

    if (locationStr == null) {
      developer.log(' No location found in storage');
      return null;
    }

    try {
      final locationJson = jsonDecode(locationStr);
      final location = LocationDto.fromJson(locationJson);
      developer.log(' Retrieved location from storage: ${location.name}');
      return location;
    } catch (e) {
      developer.log(' Error parsing location from storage: $e');
      return null;
    }
  }

  /// Get auth token
  Future<String?> getAuthToken() async {
    final token = await SecureStore.token();
    developer.log(' Token retrieved: ${token != null ? "Yes (${token.substring(0, 10)}...)" : "No"}');
    return token;
  }

  /// Save login data to storage
  Future<void> saveLoginData({
    required String token,
    required UserDto user,
    LocationDto? location,
    String? refreshToken,
  }) async {
    developer.log(' Saving login data to storage...');

    final prefs = await SharedPreferences.getInstance();

    await SecureStore.setToken(token, refreshToken: refreshToken);
    developer.log('    Token saved');

    await prefs.setString(userKey, jsonEncode(user.toJson()));
    developer.log('    User saved: ${user.username}');
    // Super admins keep the ValetFusion look; everyone else sees their venue's colour (plan §2.7).
    if (user.roles.contains('SUPER_ADMIN')) {
      BrandController.clear();
    } else {
      BrandController.apply(accentHex: user.accentColor, logo: user.logoUrl == null ? null : '$apiBaseUrl${user.logoUrl}');
    }
    // The company's plan drives the Premium stars and the drawer's plan line (staff only).
    if (loadsCompanyPlan(user.roles, user.tenantId)) PlanController.instance.load(force: true);

    if (location != null) {
      await prefs.setString(locationKey, jsonEncode(location.toJson()));
      developer.log('    Location saved: ${location.name}');
    } else {
      developer.log('    No location to save');
    }

    developer.log(' Storage save complete!');

    // Let the backend push delivery/ETA alerts to this phone (no-op until Firebase is set up).
    NotificationService.instance.registerDevice();
  }
}
