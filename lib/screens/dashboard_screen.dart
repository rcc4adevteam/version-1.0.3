import 'dart:async';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import '../services/location_service.dart';
import '../services/device_service.dart';
import '../services/api_service.dart';
import '../services/background_service.dart';
import '../services/watchdog_service.dart';
import '../services/wake_lock_service.dart';
import '../services/network_connectivity_service.dart';
import '../services/timer_coordinator.dart';
import '../services/secure_storage_service.dart';
import '../services/theme_provider.dart';
import '../services/responsive_ui_service.dart';
import '../services/update_service.dart';
import '../widgets/auto_size_text.dart';
import '../widgets/update_dialog.dart';
import '../widgets/hero_header.dart';
import '../utils/constants.dart';
import 'login_screen.dart';

class DashboardScreen extends StatefulWidget {
  final String token;
  final String deploymentCode;

  const DashboardScreen({
    super.key,
    required this.token,
    required this.deploymentCode,
  });

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> with ResponsiveStateMixin, WidgetsBindingObserver {
  final _locationService = LocationService();
  final _deviceService = DeviceService();
  final _watchdogService = WatchdogService();
  final _wakeLockService = WakeLockService();
  final _networkService = NetworkConnectivityService();
  final _timerCoordinator = TimerCoordinator();
  final FlutterLocalNotificationsPlugin _notifications = FlutterLocalNotificationsPlugin();

  // TimerCoordinator callbacks
  VoidCallback? _sessionCheckCallback;
  VoidCallback? _locationUpdateCallback;
  VoidCallback? _heartbeatCallback;
  VoidCallback? _locationMonitoringCallback;

  bool _isLoading = true;
  bool _isLocationLoading = true;
  
  StreamSubscription<ConnectivityResult>? _connectivitySubscription;
  int _locationUpdatesSent = 0;
  DateTime? _lastSuccessfulUpdate;
  bool _isOnline = true;

  bool _isCheckingSession = false;
  bool _sessionActive = true;
  DateTime? _lastSessionCheck;
  int _consecutiveSessionFailures = 0;
  static const int _maxSessionFailures = 3;
  static const Duration _sessionCheckTimeout = Duration(seconds: 8);
  static const Duration _sessionRetryDelay = Duration(seconds: 2);

  StreamSubscription<ServiceStatus>? _locationServiceStatusSubscription;
  bool _isLocationServiceEnabled = true;


  // Realtime console state
  final List<String> _consoleLines = [];
  static const int _consoleMaxLines = 60;
  void _pushConsole(String message) {
    final now = DateTime.now();
    final time = "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}";
    final line = "$time  $message";
    if (mounted) {
      setState(() {
        _consoleLines.add(line);
        if (_consoleLines.length > _consoleMaxLines) {
          _consoleLines.removeRange(0, _consoleLines.length - _consoleMaxLines);
        }
      });
    } else {
      _consoleLines.add(line);
      if (_consoleLines.length > _consoleMaxLines) {
        _consoleLines.removeRange(0, _consoleLines.length - _consoleMaxLines);
      }
    }
  }
  void _seedConsole() {
    if (_consoleLines.isNotEmpty) return;
    _consoleLines.add(_isOnline ? 'Network: ONLINE' : 'Network: OFFLINE');
    _consoleLines.add('Session: ' + (_sessionActive ? 'ACTIVE' : 'LOST'));
    _consoleLines.add('Battery: ${_deviceService.batteryLevel}%');
    _consoleLines.add('Signal: ${_deviceService.signalStatus.toUpperCase()}');
    if (_lastSuccessfulUpdate != null) {
      _consoleLines.add('Last update: ${_lastSuccessfulUpdate!.toString().substring(11, 19)} (sent: $_locationUpdatesSent)');
    }
  }

  List<Widget> _buildTextOnlyItems(BuildContext context) {
    final textStyleTitle = TextStyle(
      fontWeight: FontWeight.w700,
      fontSize: getResponsiveFont(14.0),
    );
    final textStyleValue = TextStyle(
      fontWeight: FontWeight.w800,
      fontSize: getResponsiveFont(16.0),
    );
    final textStyleSub = TextStyle(
      color: Colors.grey[700],
      fontSize: getResponsiveFont(12.0),
    );

    Widget item({required String title, required String value, String? subtitle, Color? valueColor, IconData? icon}) {
      return Padding(
        padding: EdgeInsets.only(bottom: context.responsiveFont(12.0)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (icon != null) ...[
              Icon(icon, size: getResponsiveFont(18.0), color: valueColor ?? Theme.of(context).colorScheme.primary),
              SizedBox(width: context.responsiveFont(10.0)),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: textStyleTitle),
                  SizedBox(height: context.responsiveFont(2.0)),
                  Text(value, style: textStyleValue.copyWith(color: valueColor)),
                  if (subtitle != null && subtitle.isNotEmpty) ...[
                    SizedBox(height: context.responsiveFont(2.0)),
                    Text(subtitle, style: textStyleSub),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }

    final widgets = <Widget>[
      item(
        title: 'Connection',
        value: _isOnline ? 'Online' : 'Offline',
        subtitle: _deviceService.getConnectivityDescription(),
        valueColor: _isOnline ? Colors.green : Colors.red,
        icon: _isOnline ? Icons.wifi_rounded : Icons.wifi_off_rounded,
      ),
      item(
        title: 'Battery',
        value: '${_deviceService.batteryLevel}%',
        subtitle: _deviceService.getBatteryHealthStatus(),
        valueColor: _getBatteryColor(context),
        icon: _getBatteryIcon(),
      ),
      item(
        title: 'Signal Status',
        value: _deviceService.signalStatus.toUpperCase(),
        valueColor: _getSignalColor(context),
        icon: Icons.signal_cellular_alt_rounded,
      ),
      item(
        title: 'Last Update',
        value: _lastSuccessfulUpdate?.toString().substring(11, 19) ?? 'Never',
        subtitle: 'Updates Sent: $_locationUpdatesSent',
        icon: Icons.update_rounded,
      ),
    ];

    // Location
    final position = _locationService.currentPosition;
    if (_isLocationLoading) {
      widgets.add(item(
        title: 'Location',
        value: 'Loading...',
        subtitle: 'Retrieving high-precision GPS',
        icon: Icons.gps_fixed_rounded,
      ));
    } else if (position == null) {
      widgets.add(item(
        title: 'Location',
        value: 'Unavailable',
        subtitle: 'Tap to refresh',
        icon: Icons.location_off,
      ));
    } else {
      widgets.add(item(
        title: 'Location',
        value: 'Lat: ${position.latitude.toStringAsFixed(4)}  Lng: ${position.longitude.toStringAsFixed(4)}',
        subtitle: 'Acc: ±${position.accuracy.toStringAsFixed(1)}m',
        valueColor: Colors.green,
        icon: Icons.gps_fixed_rounded,
      ));
    }

    // Session
    widgets.add(item(
      title: 'Session',
      value: _sessionActive ? 'Active' : 'Lost',
      subtitle: 'Last Check: ${_lastSessionCheck != null ? _lastSessionCheck!.toString().substring(11, 19) : 'Never'}',
      valueColor: _sessionActive ? Colors.green : Colors.red,
      icon: _sessionActive ? Icons.verified_user_rounded : Icons.error_rounded,
    ));

    return widgets;
  }
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initializeServices();
    _initializeNotifications();
    _listenForConnectivityChanges();
    _startSessionMonitoring();
    _listenToLocationServiceStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cleanupAllTimers();
    _locationService.dispose();
    _deviceService.dispose();
    _watchdogService.stopWatchdog();
    _networkService.dispose();
    _timerCoordinator.dispose();
    _connectivitySubscription?.cancel();
    _locationServiceStatusSubscription?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      // Mark app as alive when returning to foreground
      _watchdogService.markAppAsAlive();
    }
  }

  void _listenToLocationServiceStatus() {
    _locationServiceStatusSubscription = Geolocator.getServiceStatusStream().listen((ServiceStatus status) {
      if (mounted) {
        final isEnabled = (status == ServiceStatus.enabled);

        if (_isLocationServiceEnabled != isEnabled) {
          setState(() {
            _isLocationServiceEnabled = isEnabled;
          });

          if (!isEnabled) {
            _startLocationAlarm();
          } else {
            _stopLocationAlarm();
          }
        }
      }
    });
  }

  // NEW: Check location status and notify if needed (integrated with TimerCoordinator)
  void _checkLocationStatusAndNotify() async {
    try {
      final isEnabled = await Geolocator.isLocationServiceEnabled();
      if (!isEnabled) {
        _showLocationOffNotification();
      } else {
        // Location is enabled, cancel any existing notifications
        _notifications.cancel(AppConstants.locationWarningNotificationId);
      }
    } catch (e) {
      print('Dashboard: Error checking location status: $e');
    }
  }

  void _startLocationAlarm() {
    // Location monitoring is now handled by TimerCoordinator
    // Just show initial notification if location is disabled
    _checkLocationStatusAndNotify();
    print('Dashboard: Location monitoring started via TimerCoordinator.');
  }

  void _stopLocationAlarm() {
    _notifications.cancel(AppConstants.locationWarningNotificationId);
    print('Dashboard: Location monitoring stopped and notification cleared.');
  }

  Future<void> _showLocationOffNotification() async {
    const String title = 'Location Service Disabled';
    const String body = 'Location is required for the app to function correctly. Please turn it back on.';
    final AndroidNotificationDetails androidPlatformChannelSpecifics =
        AndroidNotificationDetails(
      'location_alarm_channel',
      'Location Status',
      channelDescription: 'Alarm for when location service is disabled',
      importance: Importance.max,
      priority: Priority.high,
      sound: RawResourceAndroidNotificationSound('alarm_sound'),
      playSound: true,
      ongoing: true,
      visibility: NotificationVisibility.public,
      styleInformation: const BigTextStyleInformation(
        body,
        contentTitle: title,
      ),
    );
    final NotificationDetails platformChannelSpecifics =
        NotificationDetails(android: androidPlatformChannelSpecifics);

    await _notifications.show(
      AppConstants.locationWarningNotificationId,
      title,
      body,
      platformChannelSpecifics,
    );
  }

  void _cleanupAllTimers() {
    print('Dashboard: Cleaning up timer callbacks...');
    
    // Remove TimerCoordinator callbacks
    if (_sessionCheckCallback != null) {
      _timerCoordinator.removeSessionCheckCallback(_sessionCheckCallback!);
      _sessionCheckCallback = null;
    }
    if (_locationUpdateCallback != null) {
      _timerCoordinator.removeLocationUpdateCallback(_locationUpdateCallback!);
      _locationUpdateCallback = null;
    }
    if (_heartbeatCallback != null) {
      _timerCoordinator.removeHeartbeatCallback(_heartbeatCallback!);
      _heartbeatCallback = null;
    }
    if (_locationMonitoringCallback != null) {
      _timerCoordinator.removeLocationMonitoringCallback(_locationMonitoringCallback!);
      _locationMonitoringCallback = null;
    }

    print('Dashboard: All timer callbacks cleaned up successfully');
  }

  void _startSessionMonitoring() {
    print('Dashboard: Starting session monitoring via TimerCoordinator...');

    // Remove existing callback if any
    if (_sessionCheckCallback != null) {
      _timerCoordinator.removeSessionCheckCallback(_sessionCheckCallback!);
    }

    // Register new callback
    _sessionCheckCallback = () => _verifySessionWithTimeout();
    _timerCoordinator.onSessionCheck(_sessionCheckCallback!);

    // FIXED: Perform immediate session check to initialize _lastSessionCheck
    Future.delayed(Duration(seconds: 2), () {
      _verifySessionWithTimeout();
    });

    print('Dashboard: Session monitoring started via TimerCoordinator');
  }

  Future<void> _verifySessionWithTimeout() async {
    if (_isCheckingSession) {
      print('Dashboard: Session check already in progress, skipping...');
      return;
    }

    _isCheckingSession = true;
    
    // FIXED: Add setState() wrapper for _lastSessionCheck initialization
    if (mounted) {
      setState(() {
        _lastSessionCheck = DateTime.now();
      });
    } else {
      _lastSessionCheck = DateTime.now();
    }

    try {
      print('Dashboard: Starting session verification with timeout... (${_lastSessionCheck!.toString().substring(11, 19)})');
      _pushConsole('Session check started');

      // Check network connectivity before attempting server call
      final isOnline = await _networkService.checkConnectivity();
      if (!isOnline) {
        print('Dashboard: Device is offline, skipping session verification');
        _pushConsole('Session: OFFLINE MODE (skipping server check)');
        _consecutiveSessionFailures = 0; // Reset failures when offline
        return; // Skip the server call entirely
      }

      final sessionCheckFuture = ApiService.checkStatus(
        widget.token,
        widget.deploymentCode
      );

      final statusResponse = await sessionCheckFuture.timeout(
        _sessionCheckTimeout,
        onTimeout: () {
          print('Dashboard: Session check timed out after ${_sessionCheckTimeout.inSeconds}s');
          throw TimeoutException('Session check timed out', _sessionCheckTimeout);
        },
      );

      if (statusResponse.success && statusResponse.data != null) {
        final isStillLoggedIn = statusResponse.data!['isLoggedIn'] ?? false;

        _consecutiveSessionFailures = 0;

        if (!isStillLoggedIn && _sessionActive && mounted) {
          print('Dashboard: SESSION TERMINATED BY ANOTHER DEVICE - auto-logging out');
          _sessionActive = false;
          _pushConsole('Session: LOST (another device)');
          await _handleAutomaticLogout();
        } else if (isStillLoggedIn && mounted) {
          if (!_sessionActive) {
            setState(() => _sessionActive = true);
            print('Dashboard: Session restored');
            _pushConsole('Session: RESTORED');
          } else {
            print('Dashboard: Session still active');
            _pushConsole('Session: ACTIVE');
          }
        }
      } else {
        print('Dashboard: Session check failed: ${statusResponse.message}');
        await _handleSessionCheckFailure('API error: ${statusResponse.message}');
        _pushConsole('Session check error: ${statusResponse.message}');
      }

    } on TimeoutException catch (e) {
      print('Dashboard: Session check timeout: $e');
      await _handleSessionCheckFailure('Timeout: ${e.message}');
      _pushConsole('Session check timeout');

    } catch (e) {
      print('Dashboard: Session verification failed: $e');
      await _handleSessionCheckFailure('Network error: $e');
      _pushConsole('Session check failed: $e');

    } finally {
      _isCheckingSession = false;
      
      // FIXED: Ensure UI updates after session check completes
      if (mounted) {
        setState(() {});
      }
    }
  }

  Future<void> _handleSessionCheckFailure(String reason) async {
    // Don't count network errors as session failures
    if (reason.contains('Timeout') || reason.contains('Network error')) {
      print('Dashboard: Network issue detected, staying in offline mode');
      _pushConsole('Session: NETWORK ISSUE (offline mode)');
      return; // Don't increment failure counter for network issues
    }
    
    // Only count actual session/API errors
    _consecutiveSessionFailures++;
    print('Dashboard: Session check failure #$_consecutiveSessionFailures: $reason');

    if (_consecutiveSessionFailures >= _maxSessionFailures) {
      print('Dashboard: Too many consecutive session failures ($_consecutiveSessionFailures/$_maxSessionFailures)');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(Icons.warning, color: Colors.white, size: 20),
                SizedBox(width: 8),
                Expanded(
                  child: AutoSizeText(
                    'Session verification issues detected. Check your connection.',
                    style: TextStyle(fontSize: 14),
                    maxLines: 2,
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.orange[700],
            duration: Duration(seconds: 5),
          ),
        );
      }

      _consecutiveSessionFailures = 0;
      await Future.delayed(_sessionRetryDelay);
    }
  }



  Future<void> _clearStoredCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('deploymentCode');
      await prefs.remove('token'); // FIXED: Also clear token to prevent duplication
      await prefs.setBool('isTokenLocked', false);
      
      // Also clear from SecureStorage to ensure complete cleanup
      final secureStorage = SecureStorageService();
      await secureStorage.clearToken();
      await secureStorage.clearDeploymentCode();
      
      print('Dashboard: All stored credentials cleared (SharedPreferences + SecureStorage)');
    } catch (e) {
      print('Dashboard: Error clearing credentials: $e');
    }
  }

  Future<void> _handleAutomaticLogout() async {
    print('Dashboard: HANDLING AUTOMATIC LOGOUT WITH PROPER CLEANUP');

    try {
      // Step 1: Stop background service IMMEDIATELY to prevent race condition
      try {
        await stopBackgroundServiceSafely();
        print("Dashboard: Background service stop requested immediately (auto-logout)");
      } catch (e) {
        print("Dashboard: Error stopping background service (auto-logout): $e");
      }

      // Step 2: Clear credentials IMMEDIATELY to prevent old service from continuing
      await _clearStoredCredentials();
      print("Dashboard: Credentials cleared immediately (auto-logout)");

      // Step 3: Stop all monitoring immediately
      _cleanupAllTimers();

      // Step 4: Stop services
      _locationService.dispose();
      _deviceService.dispose();
      _watchdogService.stopWatchdog();

      // Step 5: Show dialog and navigate - FIXED to prevent freezing
      if (mounted) {
        // Close any existing dialogs first
        Navigator.of(context, rootNavigator: true).popUntil((route) => route.isFirst);
        
        // Show logout dialog with immediate navigation option
        await _showAutomaticLogoutDialogFixed();
      }

    } catch (e) {
      print('Dashboard: Error during automatic logout: $e');
      // Force navigation even if dialog fails
      if (mounted) {
        _forceNavigateToLogin();
      }
    }
  }

  // FIXED: Automatic logout dialog that won't freeze
  Future<void> _showAutomaticLogoutDialogFixed() async {
    if (!mounted) return;

    // Use a completer to ensure we can always navigate
    final Completer<void> dialogCompleter = Completer<void>();
    
    // Auto-dismiss and navigate after 10 seconds if user doesn't click
    Timer(const Duration(seconds: 10), () {
      if (!dialogCompleter.isCompleted) {
        print('Dashboard: Auto-dismissing logout dialog after timeout');
        dialogCompleter.complete();
        if (mounted) {
          Navigator.of(context, rootNavigator: true).pop();
          _forceNavigateToLogin();
        }
      }
    });

    try {
      await showDialog(
        context: context,
        barrierDismissible: false,
        builder: (context) => WillPopScope(
          onWillPop: () async => false, // Prevent back button
          child: AlertDialog(
            title: Row(
              children: [
                Icon(Icons.logout, color: Colors.orange, size: 24),
                SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Session Terminated',
                    style: TextStyle(
                      color: Colors.orange[700],
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.orange.withOpacity(0.3)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.info_outline, color: Colors.orange, size: 20),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Your deployment code "${widget.deploymentCode}" was logged in from another device.',
                          style: TextStyle(
                            color: Colors.orange[700],
                            fontSize: 14,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(height: 16),
                Text(
                  'You have been automatically logged out for security. Please login again to continue.',
                  style: TextStyle(fontSize: 14),
                ),
                SizedBox(height: 12),
                Text(
                  'Time: ${DateTime.now().toString().substring(0, 19)}',
                  style: TextStyle(
                    color: Colors.grey[600],
                    fontStyle: FontStyle.italic,
                    fontSize: 12,
                  ),
                ),
                SizedBox(height: 8),
                Text(
                  'Auto-redirect in 10 seconds...',
                  style: TextStyle(
                    color: Colors.blue[600],
                    fontSize: 12,
                  ),
                ),
              ],
            ),
            actions: [
              // FIXED: Simplified button that always works
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.orange,
                    foregroundColor: Colors.white,
                    padding: EdgeInsets.symmetric(vertical: 12),
                  ),
                  onPressed: () {
                    print('Dashboard: User clicked Login Again button');
                    if (!dialogCompleter.isCompleted) {
                      dialogCompleter.complete();
                    }
                    // Force navigation immediately
                    _forceNavigateToLogin();
                  },
                  icon: Icon(Icons.login, size: 20),
                  label: Text(
                    'Login Again',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } catch (e) {
      print('Dashboard: Error showing logout dialog: $e');
      // Always ensure we can navigate
      if (!dialogCompleter.isCompleted) {
        dialogCompleter.complete();
      }
      if (mounted) {
        _forceNavigateToLogin();
      }
    }
  }

  // FIXED: Force navigation that always works
  void _forceNavigateToLogin() {
    if (!mounted) return;
    
    print('Dashboard: Force navigating to login screen...');
    
    try {
      // Remove all routes and go to login
      Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
        MaterialPageRoute(builder: (context) => const LoginScreen()),
        (route) => false,
      );
    } catch (e) {
      print('Dashboard: Error in force navigation: $e');
      // Last resort - try basic navigation
      try {
        Navigator.pushAndRemoveUntil(
          context,
          MaterialPageRoute(builder: (context) => const LoginScreen()),
          (route) => false,
        );
      } catch (e2) {
        print('Dashboard: Basic navigation also failed: $e2');
      }
    }
  }

  Widget _buildSessionStatusIndicator() {
    Color color;
    String tooltip;
    
    if (!_isOnline) {
      color = Colors.orange;
      tooltip = 'Offline Mode - App will sync when connection is restored';
    } else if (_sessionActive) {
      color = Colors.green;
      tooltip = 'Session Active - Online';
    } else {
      color = Colors.red;
      tooltip = 'Session Lost';
    }

    return Tooltip(
      message: tooltip,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: context.responsiveFont(8.0),
          vertical: context.responsiveFont(4.0),
        ),
        decoration: BoxDecoration(
          color: color.withOpacity(0.1),
          borderRadius: BorderRadius.circular(context.responsiveFont(12.0)),
          border: Border.all(color: color.withOpacity(0.3)),
        ),
        child: Container(
          width: context.responsiveFont(10.0),
          height: context.responsiveFont(10.0),
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: color.withOpacity(0.3)),
          ),
        ),
      ),
    );
  }

  Future<void> _initializeNotifications() async {
    const AndroidInitializationSettings initializationSettingsAndroid =
        AndroidInitializationSettings('@mipmap/ic_launcher');
    const InitializationSettings initializationSettings =
        InitializationSettings(android: initializationSettingsAndroid);
    await _notifications.initialize(initializationSettings);
    
    const AndroidNotificationChannel locationAlarmChannel = AndroidNotificationChannel(
      'location_alarm_channel',
      'Location Status',
      description: 'Alarm for when location service is disabled',
      importance: Importance.max,
      enableVibration: true,
      playSound: true,
    );
    
    await _notifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(locationAlarmChannel);
  }

  void _listenForConnectivityChanges() {
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((ConnectivityResult result) {
      final wasOnline = _isOnline;
      _isOnline = result != ConnectivityResult.none;

      if (mounted) {
        setState(() {});
      }

      if (!_isOnline && wasOnline) {
        _showConnectionLostNotification();
        _pushConsole('Network changed: OFFLINE');
      } else if (_isOnline && !wasOnline) {
        _handleConnectionRestored();
        _pushConsole('Network changed: ONLINE');
      }
    });
  }

  Future<void> _handleConnectionRestored() async {
    print('Dashboard: Connection restored, attempting to reconnect...');

    await _notifications.cancel(0);

    _showConnectionRestoredNotification();
    _startAdaptivePeriodicUpdates();
    await _sendLocationUpdateSafely();

    print('Dashboard: Automatic reconnection completed');
  }

  Future<void> _showConnectionLostNotification() async {
    const String title = 'Network Connection Lost';
    const String body = 'Device is offline. Location tracking continues but data cannot be sent. Will auto-reconnect when network is available.';
    final AndroidNotificationDetails androidPlatformChannelSpecifics =
        AndroidNotificationDetails(
      'connectivity_channel',
      'Connectivity',
      channelDescription: 'Channel for connectivity notifications',
      importance: Importance.max,
      priority: Priority.high,
      sound: RawResourceAndroidNotificationSound('alarm_sound'),
      enableVibration: true,
      visibility: NotificationVisibility.public,
      ongoing: true,
      fullScreenIntent: true,
      styleInformation: const BigTextStyleInformation(
        body,
        contentTitle: title,
      ),
    );
    final NotificationDetails platformChannelSpecifics =
        NotificationDetails(android: androidPlatformChannelSpecifics);
    await _notifications.show(
      0,
      title,
      body,
      platformChannelSpecifics,
    );
  }

  Future<void> _showConnectionRestoredNotification() async {
    const String title = 'Connection Restored';
    const String body = 'Network connection restored. Location tracking resumed successfully.';
    final AndroidNotificationDetails androidPlatformChannelSpecifics =
        AndroidNotificationDetails(
      'connectivity_channel',
      'Connectivity',
      channelDescription: 'Channel for connectivity notifications',
      importance: Importance.high,
      priority: Priority.high,
      enableVibration: false,
      visibility: NotificationVisibility.public,
      autoCancel: true,
      styleInformation: const BigTextStyleInformation(
        body,
        contentTitle: title,
      ),
    );
    final NotificationDetails platformChannelSpecifics =
        NotificationDetails(android: androidPlatformChannelSpecifics);
    await _notifications.show(
      1,
      title,
      body,
      platformChannelSpecifics,
    );

    Timer(const Duration(seconds: 3), () {
      _notifications.cancel(1);
    });
  }

  Future<void> _initializeServices() async {
    if (!mounted) return;

    setState(() => _isLoading = true);

    try {
      _seedConsole();
      await Future.wait([
        _initializeTimerCoordinator(),
        _initializeNetworkService(),
        _initializeDeviceService(),
        _initializeLocationTracking(),
        _initializeWatchdog(),
        _initializePermanentWakeLock(),
      ], eagerError: false);

      _startAdaptivePeriodicUpdates(); // Use adaptive updates

      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Initialization error: ${e.toString()}',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.orange,
          ),
        );
      }
    }
  }

  Future<void> _initializeTimerCoordinator() async {
    await _timerCoordinator.initialize();
    print('Dashboard: TimerCoordinator initialized');
  }

  Future<void> _initializeNetworkService() async {
    await _networkService.initialize();
    print('Dashboard: Network service initialized');
  }

  Future<void> _initializeDeviceService() async {
    await _deviceService.initialize();
    if (mounted) {
      setState(() {});

      if (_deviceService.isOnline) {
        print('Dashboard: Device is online, sending immediate status update to webapp');
        _sendLocationUpdateSafely();
      }
    }
  }

  Future<void> _initializeWatchdog() async {
    try {
      await _watchdogService.initialize(
        onAppDead: () {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('App monitoring was interrupted. Restarting services...'),
                backgroundColor: Colors.orange,
                duration: Duration(seconds: 5),
              ),
            );
            _initializeServices();
          }
        },
      );
      _watchdogService.startWatchdog();
    } catch (e) {
      print('Dashboard: Error initializing watchdog: $e');
    }
  }

  Future<void> _initializePermanentWakeLock() async {
    try {
      await _wakeLockService.initialize();
      await _wakeLockService.forceEnableForCriticalOperation();
      if (mounted) {
        setState(() {});
      }
    } catch (e) {
      Timer(const Duration(seconds: 5), () {
        _initializePermanentWakeLock();
      });
    }
  }

  Future<void> _initializeLocationTracking() async {
    if (!mounted) return;

    setState(() => _isLocationLoading = true);

    try {
      final hasAccess = await _locationService.checkLocationRequirements();
      if (hasAccess) {
        await _wakeLockService.forceEnableForCriticalOperation();

        final position = await _locationService.getCurrentPosition(
          accuracy: LocationAccuracy.bestForNavigation,
          timeout: const Duration(seconds: 15),
        );

        if (position != null && mounted) {
          setState(() => _isLocationLoading = false);
        }

        _locationService.startLocationTracking(
          (position) {
            if (mounted) {
              setState(() => _isLocationLoading = false);
            }
          },
        );

        Timer(const Duration(seconds: 20), () {
          if (mounted && _isLocationLoading) {
            setState(() => _isLocationLoading = false);
          }
        });

      } else {
        if (mounted) {
          setState(() => _isLocationLoading = false);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLocationLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Failed to initialize high-precision location: $e',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  // UPDATED: Adaptive periodic updates based on movement
  void _startAdaptivePeriodicUpdates() {
    // Register TimerCoordinator callbacks
    _registerTimerCallbacks();
    
    // Start with movement-based adaptive updates
    _scheduleNextAdaptiveUpdate();

    _sendLocationUpdateSafely();
  }

  void _registerTimerCallbacks() {
    // Register heartbeat callback
    if (_heartbeatCallback != null) {
      _timerCoordinator.removeHeartbeatCallback(_heartbeatCallback!);
    }
    _heartbeatCallback = () {
      _watchdogService.ping();
      _maintainWakeLock();
      if (mounted) {
        setState(() {});
      }
      print('Dashboard: Heartbeat sent to watchdog via TimerCoordinator');
    };
    _timerCoordinator.onHeartbeat(_heartbeatCallback!);

    // Register location update callback
    if (_locationUpdateCallback != null) {
      _timerCoordinator.removeLocationUpdateCallback(_locationUpdateCallback!);
    }
    _locationUpdateCallback = () {
      if (mounted) {
        setState(() {});
      }
    };
    _timerCoordinator.onLocationUpdate(_locationUpdateCallback!);

    // Register location monitoring callback
    if (_locationMonitoringCallback != null) {
      _timerCoordinator.removeLocationMonitoringCallback(_locationMonitoringCallback!);
    }
    _locationMonitoringCallback = () {
      _checkLocationStatusAndNotify();
    };
    _timerCoordinator.onLocationMonitoring(_locationMonitoringCallback!);
  }

  // NEW: Schedule next adaptive update based on movement
  void _scheduleNextAdaptiveUpdate() {
    // Use TimerCoordinator for location updates instead of separate timer
    // This is handled by the location update callback registered in _registerTimerCallbacks
    print('Dashboard: Adaptive location updates now handled by TimerCoordinator');
  }



  Future<void> _maintainWakeLock() async {
    final isEnabled = await _wakeLockService.checkWakeLockStatus();
    if (!isEnabled) {
      await _wakeLockService.forceEnableForCriticalOperation();
    }
  }

  Future<void> _sendLocationUpdateSafely() async {
    if (!_isOnline) {
      print('Dashboard: Offline, skipping location update');
      return;
    }

    try {
      await _sendLocationUpdate();
    } catch (e) {
      print('Dashboard: Error sending location update: $e');
    }
  }

  Future<void> _sendLocationUpdate() async {
    final position = _locationService.currentPosition;
    if (position == null) return;

    try {
      _pushConsole('Sending location update...');
      final result = await ApiService.updateLocation(
        token: widget.token,
        deploymentCode: widget.deploymentCode,
        position: position,
        batteryLevel: _deviceService.batteryLevel,
        signal: _deviceService.signalStatus,
      );

      if (result.success) {
        _locationUpdatesSent++;
        _lastSuccessfulUpdate = DateTime.now();
        print('Dashboard: Location update #$_locationUpdatesSent sent successfully');
        _pushConsole('Location sent • total: $_locationUpdatesSent');
      } else {
        print('Dashboard: Location update failed: ${result.message}');
        _pushConsole('Location failed: ${result.message}');

        if (result.message.contains('Session expired') || result.message.contains('logged in')) {
          _handleSessionExpired();
        }
      }
    } catch (e) {
      print('Dashboard: Error sending location update: $e');
      _pushConsole('Location error: $e');
    }
  }

  void _handleSessionExpired() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: AutoSizeText(
          'Session Expired',
          maxFontSize: getResponsiveFont(18.0),
        ),
        content: AutoSizeText(
          'Your session has expired or you have been logged out from another device. Please login again.',
          maxFontSize: getResponsiveFont(14.0),
        ),
        actions: [
          ElevatedButton(
            onPressed: () {
              Navigator.of(context).pop();
              _performLogout();
            },
            child: AutoSizeText(
              'OK',
              maxFontSize: getResponsiveFont(14.0),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _performLogout() async {
    var connectivityResult = await (Connectivity().checkConnectivity());
    if (connectivityResult == ConnectivityResult.none) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: AutoSizeText(
            'No network connection. Please connect to log out.',
            maxFontSize: getResponsiveFont(14.0),
          ),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: AutoSizeText(
          'Confirm Logout',
          maxFontSize: getResponsiveFont(18.0),
        ),
        content: AutoSizeText(
          'Are you sure you want to log out?',
          maxFontSize: getResponsiveFont(14.0),
        ),
        actions: [
          TextButton(
            child: AutoSizeText(
              'Cancel',
              maxFontSize: getResponsiveFont(14.0),
            ),
            onPressed: () => Navigator.of(context).pop(false),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            child: AutoSizeText(
              'Logout',
              maxFontSize: getResponsiveFont(14.0),
            ),
            onPressed: () => Navigator.of(context).pop(true),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    await _executeCancellableAction('Logging out...', () async {
      // ENHANCED LOGOUT: Force stop background service 3 times to ensure termination
      await _forceStopBackgroundService();
      
      // Clear credentials IMMEDIATELY to prevent old service from continuing
      await _clearAllCredentials();
      
      // Add logout timestamp to prevent zombie services
      await _setLogoutTimestamp();
      
      _watchdogService.stopWatchdog();
      
      // Try enhanced server logout with forceOffline
      try {
        await ApiService.logout(widget.token, widget.deploymentCode, forceOffline: true);
        print("Dashboard: Enhanced server logout completed");
      } catch (e) {
        print("Dashboard: Server logout failed (non-critical): $e");
      }
      
      // Wait 2 seconds to ensure service fully stops
      await Future.delayed(const Duration(seconds: 2));
      
      // Final verification that background service is stopped
      await _verifyBackgroundServiceStopped();
    });
  }

  // ENHANCED: Force stop background service with multiple attempts
  Future<void> _forceStopBackgroundService() async {
    print("Dashboard: Starting aggressive background service termination...");
    
    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        await stopBackgroundServiceSafely();
        print("Dashboard: Background service stop attempt #$attempt completed");
        await Future.delayed(const Duration(milliseconds: 500));
      } catch (e) {
        print("Dashboard: Background service stop attempt #$attempt failed: $e");
      }
    }
    
    print("Dashboard: Aggressive background service termination completed");
  }

  // ENHANCED: Clear all credentials from all storage locations
  Future<void> _clearAllCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('deploymentCode');
      await prefs.remove('token');
      await prefs.setBool('isTokenLocked', false);
      
      // Also clear from SecureStorage
      final secureStorage = SecureStorageService();
      await secureStorage.clearToken();
      await secureStorage.clearDeploymentCode();
      
      print("Dashboard: All credentials cleared from all storage locations");
    } catch (e) {
      print("Dashboard: Error clearing credentials: $e");
    }
  }

  // ENHANCED: Set logout timestamp to prevent zombie services
  Future<void> _setLogoutTimestamp() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('logoutTimestamp', DateTime.now().millisecondsSinceEpoch);
      print("Dashboard: Logout timestamp set to prevent zombie services");
    } catch (e) {
      print("Dashboard: Error setting logout timestamp: $e");
    }
  }

  // ENHANCED: Verify background service is actually stopped
  Future<void> _verifyBackgroundServiceStopped() async {
    try {
      final service = FlutterBackgroundService();
      final isRunning = await service.isRunning();
      
      if (isRunning) {
        print("Dashboard: WARNING - Background service still running after logout attempts");
        // Force stop one more time
        service.invoke('stopService');
        await Future.delayed(const Duration(milliseconds: 1000));
      } else {
        print("Dashboard: Background service successfully stopped");
      }
    } catch (e) {
      print("Dashboard: Error verifying background service stop: $e");
    }
  }

  Future<void> _executeCancellableAction(String title, Future<void> Function() action) async {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => Center(
        child: Card(
          child: Padding(
            padding: context.responsivePadding(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: context.responsiveFont(40.0),
                  height: context.responsiveFont(40.0),
                  child: const CircularProgressIndicator(),
                ),
                SizedBox(height: context.responsiveFont(16.0)),
                AutoSizeText(
                  title,
                  maxFontSize: getResponsiveFont(16.0),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    try {
      await action();
    } catch (e) {
      print("Dashboard: Error during action '$title': $e");
    }

    if (mounted) {
      Navigator.of(context).pop();
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (context) => const LoginScreen()),
        (route) => false,
      );
    }
  }

  Color _getBatteryColor(BuildContext context) {
    final level = _deviceService.batteryLevel;
    if (level > 50) return Colors.green;
    if (level > 20) return Colors.orange;
    return Colors.red;
  }

  IconData _getBatteryIcon() {
    final level = _deviceService.batteryLevel;
    final state = _deviceService.batteryState;
    if (state.toString().contains('charging')) return Icons.battery_charging_full_rounded;
    if (level > 80) return Icons.battery_full_rounded;
    if (level > 60) return Icons.battery_6_bar_rounded;
    if (level > 40) return Icons.battery_4_bar_rounded;
    if (level > 20) return Icons.battery_2_bar_rounded;
    return Icons.battery_1_bar_rounded;
  }

  Color _getSignalColor(BuildContext context) {
    return SignalStatus.getColor(_deviceService.signalStatus);
  }

  Future<void> _refreshLocation() async {
    setState(() => _isLocationLoading = true);
    try {
      final position = await _locationService.getCurrentPosition();
      if (position != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Location refreshed (±${position.accuracy.toStringAsFixed(1)}m)',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.green,
          ),
        );
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Failed to get location.',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Failed to refresh location: $e',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLocationLoading = false);
      }
    }
  }

  Future<void> _refreshDashboard() async {
    print('Dashboard: Starting pull-to-refresh...');

    try {
      await Future.wait([
        _deviceService.refreshDeviceInfo(),
        _refreshLocation(),
        _sendLocationUpdateSafely(),
      ], eagerError: false);

      if (mounted) {
        setState(() {});
      }

      print('Dashboard: Pull-to-refresh completed successfully');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Dashboard refreshed successfully',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.green,
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      print('Dashboard: Error during pull-to-refresh: $e');

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: AutoSizeText(
              'Refresh failed: ${e.toString()}',
              maxFontSize: getResponsiveFont(14.0),
            ),
            backgroundColor: Colors.orange,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);

    return PopScope(
      canPop: false,
      child: Scaffold(
        body: Stack(
          children: [
            Scaffold(
              appBar: AppBar(
                title: AutoSizeText(
                  'Device Monitor',
                  maxFontSize: getResponsiveFont(20.0),
                ),
                actions: [
                  _buildSessionStatusIndicator(),
                  SizedBox(width: context.responsiveFont(8.0)),
                  IconButton(
                    icon: Icon(
                      Icons.system_update_rounded,
                      size: ResponsiveUIService.getResponsiveIconSize(
                        context: context,
                        baseIconSize: 24.0,
                      ),
                    ),
                    onPressed: _checkForUpdates,
                    tooltip: 'Check for Updates',
                  ),
                  SizedBox(width: context.responsiveFont(8.0)),
                  IconButton(
                    icon: Icon(
                      themeProvider.themeMode == ThemeMode.dark
                          ? Icons.light_mode_rounded
                          : Icons.dark_mode_rounded,
                      size: ResponsiveUIService.getResponsiveIconSize(
                        context: context,
                        baseIconSize: 24.0,
                      ),
                    ),
                    onPressed: () {
                      themeProvider.toggleTheme();
                    },
                    tooltip: 'Toggle Theme',
                  ),
                ],
              ),
              body: _isLoading
                  ? Center(
                      child: SizedBox(
                        width: context.responsiveFont(48.0),
                        height: context.responsiveFont(48.0),
                        child: CircularProgressIndicator(
                          strokeWidth: context.responsiveFont(3.0),
                        ),
                      ),
                    )
                  : Column(
                      children: [
                        HeroHeader(
                          title: 'Device Monitor',
                          subtitle: 'Deployment: ${widget.deploymentCode}',
                          leadingIcon: Icons.shield_rounded,
                          consoleLines: _buildRealtimeConsoleLines(),
                        ),
                        SizedBox(height: context.responsiveFont(8.0)),
                        Expanded(
                          child: RefreshIndicator(
                            onRefresh: _refreshDashboard,
                            child: ListView(
                              padding: EdgeInsets.symmetric(
                                horizontal: context.responsiveFont(16.0),
                                vertical: context.responsiveFont(8.0),
                              ),
                              children: _buildTextOnlyItems(context),
                            ),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.all(context.responsiveFont(16.0)),
                          child: SizedBox(
                            width: double.infinity,
                            height: ResponsiveUIService.getResponsiveButtonHeight(
                              context: context,
                              baseHeight: 48.0,
                            ),
                            child: ElevatedButton.icon(
                              onPressed: _performLogout,
                              icon: Icon(Icons.logout),
                              label: AutoSizeText(
                                'Logout',
                                maxFontSize: getResponsiveFont(16.0),
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.red,
                                foregroundColor: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
            if (!_isLocationServiceEnabled)
              Container(
                color: Colors.black.withOpacity(0.85),
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.location_off,
                        color: Colors.white,
                        size: 80,
                      ),
                      SizedBox(height: 20),
                      Text(
                        'Location is required to continue',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 20.0,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  List<String> _buildRealtimeConsoleLines() {
    if (_consoleLines.isEmpty) {
      _seedConsole();
    }
    return _consoleLines;
  }

  // Removed grid aspect ratio helper (text-only mode)

  // Removed session card (text-only mode)

  // NEW: Movement statistics card showing adaptive update intervals
  // Removed movement stats card (text-only mode)

  // Removed location card (text-only mode)

  Future<void> _checkForUpdates() async {
    try {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              ),
              SizedBox(width: 12),
              Text('Checking for updates...'),
            ],
          ),
          backgroundColor: Colors.blue[800],
          duration: Duration(seconds: 2),
        ),
      );

      final updateService = UpdateService();
      final result = await updateService.checkForUpdates();

      ScaffoldMessenger.of(context).clearSnackBars();

      if (result.hasUpdate && result.updateInfo != null) {
        showDialog(
          context: context,
          builder: (context) => UpdateDialog(
            updateInfo: result.updateInfo!,
            currentVersion: result.currentVersion,
          ),
        );
      } else if (result.error != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(Icons.error, color: Colors.white, size: 20),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Update check failed: ${result.error}',
                    style: TextStyle(fontSize: 14),
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.red[800],
            duration: Duration(seconds: 5),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(Icons.check_circle, color: Colors.white, size: 20),
                SizedBox(width: 8),
                Text(
                  'You are using the latest version.',
                  style: TextStyle(fontSize: 14),
                ),
              ],
            ),
            backgroundColor: Colors.green[800],
            duration: Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(Icons.error, color: Colors.white, size: 20),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Update check failed: $e',
                  style: TextStyle(fontSize: 14),
                ),
              ),
            ],
          ),
          backgroundColor: Colors.red[800],
          duration: Duration(seconds: 5),
        ),
      );
    }
  }
}