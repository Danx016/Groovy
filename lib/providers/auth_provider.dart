import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import '../models/models.dart';
import '../services/services.dart';
import '../services/groovy_api_service.dart';
import '../services/google_auth_service.dart';

enum AuthState {
  unknown,
  unauthenticated,
  authenticating,
  authenticated,
  offlineMode,
  error,
}

class AuthProvider extends ChangeNotifier {
  final StorageService _storageService;
  final GroovyApiService _apiService = GroovyApiService();

  AuthState _state = AuthState.unknown;
  String? _error;
  GroovyUser? _currentUser;
  String? _token;
  bool _disposed = false;
  Timer? _heartbeatTimer;

  AuthProvider([dynamic legacyParam, StorageService? storageService])
      : _storageService = (storageService ?? (legacyParam is StorageService ? legacyParam : StorageService())) {
    _apiService.onUnauthorized = handleSessionExpired;
    _loadSavedSession();
  }

  Future<void> handleSessionExpired() async {
    if (_state != AuthState.authenticated && _token == null) return;
    _stopSessionHeartbeat();
    await _storageService.clearUserAuth();
    try {
      GroovyConnectService().updateAuth(token: null, userId: null, userEmail: null);
    } catch (_) {}
    _currentUser = null;
    _token = null;
    _error = 'Tu sesión ha expirado. Por favor, inicia sesión nuevamente.';
    _state = AuthState.unauthenticated;
    notifyListeners();
  }

  void _startSessionHeartbeat() {
    _heartbeatTimer?.cancel();
    if (_token == null || _token!.isEmpty) return;
    
    // Immediate ping on active session
    _apiService.pingSession(_token!);

    // Periodic heartbeat every 30 seconds while app is open and connected
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_token != null && _token!.isNotEmpty && !_disposed) {
        _apiService.pingSession(_token!);
      }
    });
  }

  void _stopSessionHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    if (_token != null && _token!.isNotEmpty) {
      _apiService.leaveSession(_token!);
    }
  }

  @override
  void dispose() {
    _stopSessionHeartbeat();
    _disposed = true;
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  bool _isInitialLoading = true;
  bool get isInitialLoading => _isInitialLoading;

  AuthState get state => _state;
  String? get error => _error;
  dynamic get config => null;
  GroovyUser? get currentUser => _currentUser;
  String? get token => _token;
  bool get isAuthenticated => _state == AuthState.authenticated || _state == AuthState.offlineMode;
  bool get hasOfflineContent => false;

  Future<void> _loadSavedSession() async {
    _state = AuthState.authenticating;
    notifyListeners();

    try {
      final savedToken = await _storageService.getUserToken();
      final savedProfile = await _storageService.getUserProfile();

      if (savedToken != null && savedToken.isNotEmpty) {
        _token = savedToken;
        if (savedProfile != null) {
          try {
            _currentUser = GroovyUser.fromJson(savedProfile);
          } catch (_) {}
        }
        // Fallback user placeholder if profile JSON was null, so session is never lost prematurely
        _currentUser ??= GroovyUser(
          id: 0,
          name: 'Usuario Groovy',
          email: '',
        );
        _state = AuthState.authenticated;
        _isInitialLoading = false;
        try {
          GroovyConnectService().updateAuth(
            token: _token,
            userId: _currentUser?.id,
            userEmail: _currentUser?.email,
          );
        } catch (_) {}
        notifyListeners();

        // Start real-time presence heartbeat
        _startSessionHeartbeat();

        // Refresh user profile and cloud data in background (heals profile if it was null)
        Future.delayed(const Duration(seconds: 1), () {
          if (!_disposed && _state == AuthState.authenticated) {
            _refreshUserProfile();
            syncUserDataFromCloud();
          }
        });
      } else {
        _state = AuthState.unauthenticated;
        _isInitialLoading = false;
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[AuthProvider] Error loading saved session: $e');
      _state = AuthState.unauthenticated;
      _isInitialLoading = false;
      notifyListeners();
    }
  }

  Future<void> _refreshUserProfile() async {
    if (_token == null) return;
    try {
      final user = await _apiService.getMe(_token!);
      if (user != null) {
        _currentUser = user;
        await _storageService.saveUserAuth(token: _token!, userJson: user.toJson());
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[AuthProvider] Refresh profile error: $e');
    }
  }

  Future<void> syncUserDataFromCloud() async {
    if (_token == null || _token!.isEmpty) return;
    try {
      final historySongs = await _apiService.getHistory(_token!, limit: 100);
      final favoriteSongs = await _apiService.getFavorites(_token!);

      final db = LibraryDatabaseService();
      final allToSave = <Song>[...historySongs, ...favoriteSongs];
      if (allToSave.isNotEmpty) {
        await db.insertSongsBatch(allToSave);
      }

      if (historySongs.isNotEmpty) {
        await RecommendationService().seedFromHistory(historySongs);
      }
    } catch (e) {
      debugPrint('[AuthProvider] Sync cloud error: $e');
    }
  }

  Future<bool> registerUser({
    required String name,
    required String email,
    required String password,
  }) async {
    _state = AuthState.authenticating;
    _error = null;
    notifyListeners();

    final response = await _apiService.register(
      name: name,
      email: email,
      password: password,
    );

    if (response.success && response.token != null && response.user != null) {
      _token = response.token;
      _currentUser = response.user;
      await _storageService.saveUserAuth(token: _token!, userJson: _currentUser!.toJson());

      _state = AuthState.authenticated;
      try {
        GroovyConnectService().updateAuth(
          token: _token,
          userId: _currentUser?.id,
          userEmail: _currentUser?.email,
        );
      } catch (_) {}
      notifyListeners();
      _startSessionHeartbeat();
      syncUserDataFromCloud();
      return true;
    } else {
      _error = response.error ?? 'Error al registrar usuario.';
      _state = AuthState.error;
      notifyListeners();
      return false;
    }
  }

  Future<bool> loginUser({
    required String email,
    required String password,
  }) async {
    _state = AuthState.authenticating;
    _error = null;
    notifyListeners();

    final response = await _apiService.login(
      email: email,
      password: password,
    );

    if (response.success && response.token != null && response.user != null) {
      _token = response.token;
      _currentUser = response.user;
      await _storageService.saveUserAuth(token: _token!, userJson: _currentUser!.toJson());

      _state = AuthState.authenticated;
      try {
        GroovyConnectService().updateAuth(
          token: _token,
          userId: _currentUser?.id,
          userEmail: _currentUser?.email,
        );
      } catch (_) {}
      notifyListeners();
      _startSessionHeartbeat();
      syncUserDataFromCloud();
      return true;
    } else {
      _error = response.error ?? 'Correo o contraseña incorrectos.';
      _state = AuthState.error;
      notifyListeners();
      return false;
    }
  }

  Future<bool> signInWithGoogle() async {
    _state = AuthState.authenticating;
    _error = null;
    notifyListeners();

    try {
      final googleUser = await GoogleAuthService().signIn();
      if (googleUser == null) {
        _state = _token != null ? AuthState.authenticated : AuthState.unauthenticated;
        notifyListeners();
        return false;
      }

      final response = await _apiService.loginWithGoogle(
        email: googleUser.email,
        name: googleUser.name,
        googleId: googleUser.id,
        avatarUrl: googleUser.avatarUrl,
        idToken: googleUser.idToken,
      );

      if (response.success && response.token != null && response.user != null) {
        _token = response.token;
        _currentUser = response.user;
        await _storageService.saveUserAuth(token: _token!, userJson: _currentUser!.toJson());

        _state = AuthState.authenticated;
        try {
          GroovyConnectService().updateAuth(
            token: _token,
            userId: _currentUser?.id,
            userEmail: _currentUser?.email,
          );
        } catch (_) {}
        notifyListeners();
        _startSessionHeartbeat();
        syncUserDataFromCloud();
        return true;
      } else {
        _error = response.error ?? 'Error al iniciar sesión con Google.';
        _state = AuthState.error;
        notifyListeners();
        return false;
      }
    } catch (e) {
      debugPrint('[AuthProvider] Google sign-in exception: $e');
      _error = 'Error de inicio de sesión con Google: ${e.toString().replaceAll('Exception: ', '')}';
      _state = AuthState.error;
      notifyListeners();
      return false;
    }
  }

  Future<bool> updateUserProfile({
    required String name,
    String? avatarUrl,
  }) async {
    _error = null;
    if (_currentUser == null) return false;

    // 1. If online and has token, sync with backend
    if (_token != null && _token!.isNotEmpty) {
      final response = await _apiService.updateProfile(
        token: _token!,
        name: name,
        avatarUrl: avatarUrl,
      );
      if (response.success && response.user != null) {
        _currentUser = response.user;
        await _storageService.saveUserAuth(token: _token!, userJson: _currentUser!.toJson());
        notifyListeners();
        return true;
      }
    }

    // 2. Local fallback update
    _currentUser = GroovyUser(
      id: _currentUser?.id ?? 1,
      name: name.trim(),
      email: _currentUser?.email ?? '',
      avatarUrl: avatarUrl ?? _currentUser?.avatarUrl,
      createdAt: _currentUser?.createdAt,
    );

    if (_token != null) {
      await _storageService.saveUserAuth(token: _token!, userJson: _currentUser!.toJson());
    } else {
      await _storageService.saveUserProfile(_currentUser!.toJson());
    }
    notifyListeners();
    return true;
  }

  void enterOfflineMode() {
    OfflineService().setOfflineMode(true);
    _currentUser ??= GroovyUser(
      id: 0,
      name: 'Invitado',
      email: 'guest@groovy.local',
      createdAt: DateTime.now().toIso8601String(),
    );
    _state = AuthState.offlineMode;
    notifyListeners();
  }

  Future<void> logout() async {
    _stopSessionHeartbeat();
    final offlineService = OfflineService();
    if (offlineService.isBackgroundDownloadActive) {
      offlineService.cancelBackgroundDownload();
    }

    try {
      await DefaultCacheManager().emptyCache();
    } catch (_) {}
    try {
      await BpmAnalyzerService().clearCache();
    } catch (_) {}
    try {
      await offlineService.deleteAllDownloads();
    } catch (_) {}
    try {
      await GoogleAuthService().signOut();
    } catch (_) {}

    await _storageService.clearUserAuth();
    _currentUser = null;
    _token = null;
    _state = AuthState.unauthenticated;
    notifyListeners();
  }

  Future<void> disconnect() => logout();

  bool get isLocalOnlyMode => false;
}
