// lib/l10n/staff/ar_supervisor.dart
//
// Arabic for the supervisor screens (Today / History, check-in/out, location prompts, the
// Android "checked in" notification) - keys are the exact English text passed to tr()/trNow().
// Placeholders use {name}. To be reviewed by a native speaker before a store release.
const Map<String, String> arSupervisor = {
  // Tabs and header
  'History': 'السجل',
  "Today's visits": 'زيارات اليوم',
  'No visits yet today.': 'لا توجد زيارات اليوم بعد.',
  'Your properties': 'مواقعك',
  'No properties are assigned to you yet. Ask your manager to assign them on the portal.':
      'لم يتم تعيين أي مواقع لك بعد. اطلب من مديرك تعيينها عبر البوابة.',

  // Status card
  'Off duty': 'خارج الخدمة',
  'Pick the property you are at and check in.': 'اختر الموقع الذي أنت فيه وسجّل حضورك.',
  'On site at {property}': 'في الموقع: {property}',
  'Since {time}': 'منذ {time}',
  'Outside the property radius - {d} away': 'خارج نطاق الموقع - على بُعد {d}',
  'Checked in at {property} since {time}': 'مسجّل الحضور في {property} منذ {time}',
  'Checked in at {property}': 'مسجّل الحضور في {property}',
  'No GPS': 'لا يوجد GPS',

  // Property list / check-in
  '{m} m': '{m} م',
  '{km} km': '{km} كم',
  'Inside radius': 'داخل النطاق',
  'No position': 'بلا إحداثيات',
  'Open {hours}': 'مفتوح {hours}',
  'Check in at {property}': 'تسجيل الحضور في {property}',
  'Waiting for your GPS position...': 'بانتظار تحديد موقعك عبر GPS...',
  'Move within {r} m of {property} to check in.': 'اقترب لمسافة {r} م من {property} لتسجيل الحضور.',
  'You are outside the property radius.': 'أنت خارج نطاق الموقع.',
  'Too far from {property}': 'بعيد جدًا عن {property}',
  'You are {d} away. Move within {r} m of the property to check in (GPS ±{a} m).':
      'أنت على بُعد {d}. اقترب لمسافة {r} م من الموقع لتسجيل الحضور (دقة GPS ±{a} م).',
  'You are {d} away - check in anyway?': 'أنت على بُعد {d} - هل تريد تسجيل الحضور رغم ذلك؟',
  'Your check-in at {property} will be marked as off-site (GPS ±{a} m).':
      'سيتم تسجيل حضورك في {property} على أنه خارج الموقع (دقة GPS ±{a} م).',
  'Check in anyway': 'تسجيل الحضور رغم ذلك',
  'Checked in at {property} (GPS ±{a} m).': 'تم تسجيل الحضور في {property} (دقة GPS ±{a} م).',
  'Allow location for ValetFusion to check in.': 'اسمح لتطبيق ValetFusion بالوصول إلى موقعك لتسجيل الحضور.',
  'No GPS fix. Move outside or near a window and try again.': 'تعذّر تحديد الموقع. اخرج أو اقترب من نافذة وحاول مرة أخرى.',

  // GPS fix dialog
  'Getting your GPS position...': 'جارٍ تحديد موقعك عبر GPS...',
  'Waiting for GPS': 'بانتظار GPS',
  'Accuracy ±{m} m': 'الدقة ±{m} م',

  // Checked in
  'Time on duty': 'مدة الخدمة',
  'Property position not set': 'إحداثيات الموقع غير محددة',
  'On site - {d} from the property': 'في الموقع - على بُعد {d} من نقطة الموقع',
  'Outside - {d} from the property (radius {r} m)': 'خارج الموقع - على بُعد {d} (النطاق {r} م)',
  'GPS accuracy ±{m} m': 'دقة GPS ±{m} م',
  'Last report {time}': 'آخر إرسال {time}',
  'Keep the app open on iPhone so your visit is recorded.': 'أبقِ التطبيق مفتوحًا على iPhone ليتم تسجيل زيارتك.',

  // Check-out
  'Check out of {property}?': 'تسجيل الانصراف من {property}؟',
  'Your visit ends now and your location stops being recorded.': 'تنتهي زيارتك الآن ويتوقف تسجيل موقعك.',
  'No GPS fix': 'تعذّر تحديد الموقع',
  'Check out without your position? Head office will see the check-out without a location.':
      'تسجيل الانصراف بدون موقعك؟ سيرى المكتب الرئيسي الانصراف بدون إحداثيات.',
  'Checked out of {property} - {d} ({s} on site).': 'تم تسجيل الانصراف من {property} - {d} ({s} في الموقع).',
  'Checked out of {property}.': 'تم تسجيل الانصراف من {property}.',
  'You are still checked in': 'ما زلت مسجّل الحضور',
  'Logging out stops recording your visit at {property}. Check out first if you are leaving.':
      'تسجيل الخروج يوقف تسجيل زيارتك في {property}. سجّل الانصراف أولًا إذا كنت مغادرًا.',

  // Location permission
  'Location for your visits': 'الموقع لتسجيل زياراتك',
  'ValetFusion uses your location to check you in at a property and, while you are checked in, to record that you are on site. Nothing is shared when you are off duty.':
      'يستخدم ValetFusion موقعك لتسجيل حضورك في الموقع، وأثناء تسجيل حضورك لتأكيد وجودك فيه. لا تتم مشاركة أي شيء وأنت خارج الخدمة.',
  'Continue': 'متابعة',
  'Location is turned off on this phone. Turn it on to check in and record your visits.':
      'خدمة الموقع متوقفة على هذا الهاتف. شغّلها لتسجيل الحضور وتسجيل زياراتك.',
  'Turn on location': 'تشغيل الموقع',
  'Location is blocked for ValetFusion. Open settings and allow location while using the app.':
      'الوصول إلى الموقع محظور لتطبيق ValetFusion. افتح الإعدادات واسمح بالموقع أثناء استخدام التطبيق.',
  'Open settings': 'فتح الإعدادات',
  'ValetFusion needs your location to check you in at a property and record your visit.':
      'يحتاج ValetFusion إلى موقعك لتسجيل حضورك في الموقع وتسجيل زيارتك.',

  // Offline
  'Offline': 'غير متصل',
  'Offline - {n} points waiting': 'غير متصل - {n} نقطة بانتظار الإرسال',

  // History
  'My visits - last {n} days': 'زياراتي - آخر {n} أيام',
  'No visits in the last {n} days.': 'لا توجد زيارات في آخر {n} أيام.',
  'Total {d}': 'الإجمالي {d}',
  '{from} - now': '{from} - الآن',
  '{d} on site': '{d} في الموقع',
  '{d} outside': '{d} خارج الموقع',
  'Checked in off-site': 'سُجّل الحضور خارج الموقع',
  'Checked in off-site ({m} m away)': 'سُجّل الحضور خارج الموقع (على بُعد {m} م)',
  'In progress': 'جارية',

  // Android notification while checked in
  'ValetFusion - checked in at {property}': 'ValetFusion - مسجّل الحضور في {property}',
  'Your visit is being recorded until you check out.': 'يتم تسجيل زيارتك حتى تسجّل الانصراف.',
  'Supervisor visit': 'زيارة المشرف',
};
