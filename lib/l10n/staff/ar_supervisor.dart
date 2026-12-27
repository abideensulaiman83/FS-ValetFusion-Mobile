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

  // ---- 1.3.21 supervisor v2 -----------------------------------------------------------------
  // Header / quick contact
  'Call my manager': 'الاتصال بمديري',
  'Call {name}': 'الاتصال بـ {name}',
  'Change profile photo': 'تغيير صورة الملف الشخصي',
  'Loading...': 'جارٍ التحميل...',

  // Check-in photo (selfie)
  'Check-in photo': 'صورة تسجيل الحضور',
  'A photo is required to check in.': 'الصورة مطلوبة لتسجيل الحضور.',
  'A photo of you is taken when you check in.': 'تُلتقط صورة لك عند تسجيل الحضور.',
  'Add photo': 'إضافة صورة',
  'Remove photo': 'إزالة الصورة',
  'Make sure your face is clear. This photo is sent with your check-in at {property}.':
      'تأكد من وضوح وجهك. تُرسل هذه الصورة مع تسجيل حضورك في {property}.',
  'Retake': 'إعادة الالتقاط',
  'Use photo': 'استخدام الصورة',

  // Profile photo
  'Profile photo': 'صورة الملف الشخصي',
  'Take a photo': 'التقاط صورة',
  'Choose from gallery': 'اختيار من المعرض',
  'Profile photo updated.': 'تم تحديث صورة الملف الشخصي.',
  'This photo could not be read. Try another one.': 'تعذّرت قراءة هذه الصورة. جرّب صورة أخرى.',
  'Move and zoom': 'حرّك وكبّر',

  // Offline check-in
  'No signal - your check-in at {property} is saved and will be sent when you are back online.':
      'لا توجد إشارة - تم حفظ تسجيل حضورك في {property} وسيُرسل عند عودة الاتصال.',
  'Your check-in could not be sent': 'تعذّر إرسال تسجيل حضورك',
  'The server refused the saved check-in: {reason}. Check in again.': 'رفض الخادم تسجيل الحضور المحفوظ: {reason}. سجّل الحضور مرة أخرى.',
  'Cancel this check-in?': 'إلغاء تسجيل الحضور هذا؟',
  'The check-in at {property} saved on this phone is deleted and not sent.':
      'سيتم حذف تسجيل الحضور في {property} المحفوظ على هذا الهاتف ولن يُرسل.',
  'Delete check-in': 'حذف تسجيل الحضور',
  'Check-in waiting to send': 'تسجيل حضور بانتظار الإرسال',
  '{n} points waiting': '{n} نقطة بانتظار الإرسال',
  'Sending saved data': 'جارٍ إرسال البيانات المحفوظة',
  'You are offline': 'أنت غير متصل',
  'Check-ins and your position are saved on this phone and sent when you are back online.':
      'يتم حفظ تسجيلات الحضور وموقعك على هذا الهاتف وإرسالها عند عودة الاتصال.',
  'Checked in at {property} - waiting to send': 'تم تسجيل الحضور في {property} - بانتظار الإرسال',
  'Saved on this phone at {time}. It is sent as soon as you are online.': 'حُفظ على هذا الهاتف الساعة {time}. سيُرسل فور عودة الاتصال.',
  'Waiting to send': 'بانتظار الإرسال',
  'Checked in {time} (GPS ±{a} m)': 'سُجّل الحضور {time} (دقة GPS ±{a} م)',

  // Left the property
  'Outside your property': 'أنت خارج موقعك',
  'You are {d} from {property} - return or check out.': 'أنت على بُعد {d} من {property} - عُد أو سجّل الانصراف.',
  'You are outside {property}. Please return or check out.': 'أنت خارج {property}. يرجى العودة أو تسجيل الانصراف.',
  'You are outside the property. Please return or check out.': 'أنت خارج الموقع. يرجى العودة أو تسجيل الانصراف.',
  "I'm on a break": 'أنا في استراحة',

  // Arrival suggestion
  "You're at {property} - check in?": 'أنت في {property} - هل تريد تسجيل الحضور؟',
  '{d} from the entrance point': 'على بُعد {d} من نقطة الموقع',

  // Break
  'Break': 'استراحة',
  'On a break': 'في استراحة',
  'On a break - {reason}': 'في استراحة - {reason}',
  'Start a break': 'بدء استراحة',
  'Breaks can last up to {n} min.': 'يمكن أن تستمر الاستراحة حتى {n} دقيقة.',
  'Prayer': 'صلاة',
  'Meal': 'وجبة',
  'Rest': 'راحة',
  'Reason (optional)': 'السبب (اختياري)',
  'Start break': 'بدء الاستراحة',
  'End break': 'إنهاء الاستراحة',
  'Break time': 'مدة الاستراحة',
  'Over by {d}': 'تجاوزت بـ {d}',
  '{d} left of {n} min': 'متبقٍ {d} من {n} دقيقة',
  '{n} min of your break left.': 'تبقّى {n} دقيقة من استراحتك.',
  'Your break time is over. Please end your break.': 'انتهى وقت استراحتك. يرجى إنهاء الاستراحة.',
  'Your break time is over. Please end your break in the app.': 'انتهى وقت استراحتك. يرجى إنهاء الاستراحة من التطبيق.',
  'Break time is over': 'انتهى وقت الاستراحة',
  'Break started. Enjoy - tap End break when you are back.': 'بدأت الاستراحة. اضغط "إنهاء الاستراحة" عند عودتك.',
  'Break ended.': 'انتهت الاستراحة.',
  'Welcome back - your break lasted {d}.': 'مرحبًا بعودتك - استمرت استراحتك {d}.',

  // Notes / incidents
  'Incident': 'حادثة',
  'Add a note': 'إضافة ملاحظة',
  'Report an incident': 'الإبلاغ عن حادثة',
  'What happened?': 'ماذا حدث؟',
  'Who, what, where - and what was done about it': 'من، ماذا، أين - وما الإجراء الذي اتُّخذ',
  'Photos ({n} of {max})': 'الصور ({n} من {max})',
  'Camera': 'الكاميرا',
  'Gallery': 'المعرض',
  'Send incident report': 'إرسال بلاغ الحادثة',
  'Save note': 'حفظ الملاحظة',
  'Write what happened first.': 'اكتب ما حدث أولًا.',
  'No connection. Your note is still here - try again when you have signal.':
      'لا يوجد اتصال. ملاحظتك ما زالت هنا - حاول مرة أخرى عند توفر الإشارة.',
  'Incident reported.': 'تم الإبلاغ عن الحادثة.',
  'Note saved.': 'تم حفظ الملاحظة.',
  "Today's notes": 'ملاحظات اليوم',
  '{n} sent': 'أُرسل {n}',
  'Notes and incidents': 'الملاحظات والحوادث',
  'No notes for this visit.': 'لا توجد ملاحظات لهذه الزيارة.',
  '{n} notes': '{n} ملاحظات',
  '{n} incidents': '{n} حوادث',

  // Today's plan
  "Today's plan": 'خطة اليوم',
  '{done} of {total} visited': 'تمت زيارة {done} من {total}',
  'Any time': 'أي وقت',
  'Scheduled {time}': 'موعد {time}',
  'You are here now': 'أنت هنا الآن',
  'Visited': 'تمت الزيارة',
  'Visited today': 'تمت الزيارة اليوم',
  'Not visited yet': 'لم تتم الزيارة بعد',

  // Property list
  '{n} assigned': '{n} موقعًا معيّنًا',
  '{n} of {total} match': '{n} من {total} مطابق',
  'Distance': 'المسافة',
  'Name': 'الاسم',
  'Nearest first': 'الأقرب أولًا',
  'A to Z': 'أبجديًا',
  'Search name, client, address or area': 'ابحث بالاسم أو العميل أو العنوان أو المنطقة',
  'All areas': 'كل المناطق',
  'No property matches your search.': 'لا يوجد موقع يطابق بحثك.',
  'Show more ({n} left)': 'عرض المزيد (متبقٍ {n})',
  'Property details': 'تفاصيل الموقع',

  // Property details
  '{d} away': 'على بُعد {d}',
  'You are inside the check-in radius ({r} m).': 'أنت داخل نطاق تسجيل الحضور ({r} م).',
  'Check-in radius {r} m': 'نطاق تسجيل الحضور {r} م',
  'Address': 'العنوان',
  'Area': 'المنطقة',
  'Opening hours': 'ساعات العمل',
  'Site contact': 'جهة الاتصال في الموقع',
  'Call': 'اتصال',
  'Navigate': 'الاتجاهات',
  'Navigate with': 'الاتجاهات باستخدام',
  'Check in here': 'تسجيل الحضور هنا',
  'No app on this phone can open this.': 'لا يوجد تطبيق على هذا الهاتف يمكنه فتح هذا.',

  // History (month)
  'Previous month': 'الشهر السابق',
  'Next month': 'الشهر التالي',
  'Days worked': 'أيام العمل',
  'Visits': 'الزيارات',
  'Outside the radius': 'خارج النطاق',
  'No visits this month.': 'لا توجد زيارات هذا الشهر.',
  'Checked out': 'تسجيل الانصراف',
  'On site': 'في الموقع',
  'Check-in position': 'موقع تسجيل الحضور',
  '{m} m away': 'على بُعد {m} م',
  'Off-site': 'خارج الموقع',

  // Shift mode (1.3.22)
  'Start your shift when you begin work. Your location is recorded until you end it.':
      'ابدأ ورديتك عند بدء العمل. يتم تسجيل موقعك حتى تنهيها.',
  'Start shift': 'بدء الوردية',
  'Shift in progress': 'الوردية قيد التشغيل',
  'Shift time': 'مدة الوردية',
  'At {property}': 'في {property}',
  'Unknown location': 'موقع غير معروف',
  'Travelled {d}': 'المسافة المقطوعة {d}',
  'End shift': 'إنهاء الوردية',
  'End your shift?': 'إنهاء ورديتك؟',
  'Your location stops being recorded.': 'سيتوقف تسجيل موقعك.',
  'This will also check you out of {property}. Your location stops being recorded.':
      'سيتم أيضًا تسجيل انصرافك من {property}. سيتوقف تسجيل موقعك.',
  'Shift started. Your location is recorded until you end it.': 'بدأت الوردية. يتم تسجيل موقعك حتى تنهيها.',
  'Shift ended - {d} on duty.': 'انتهت الوردية - {d} في الخدمة.',
  'Allow location for ValetFusion to start your shift.': 'اسمح لتطبيق ValetFusion بالوصول إلى موقعك لبدء الوردية.',
  'No signal. Connect to the internet and try again.': 'لا توجد إشارة. اتصل بالإنترنت وحاول مرة أخرى.',
  'Your shift has ended': 'انتهت ورديتك',
  'Head office, or the system at the end of the maximum shift length, ended your shift. Start a new shift if you are still working.':
      'أنهى المكتب الرئيسي ورديتك، أو أنهاها النظام عند بلوغ الحد الأقصى لمدتها. ابدأ وردية جديدة إذا كنت ما زلت تعمل.',
  'Your visit ends now. Your shift keeps being recorded.': 'تنتهي زيارتك الآن. يستمر تسجيل ورديتك.',
  'Your shift is still on': 'ما زالت ورديتك قائمة',
  'Logging out stops recording your shift. End your shift first if you are done.':
      'تسجيل الخروج يوقف تسجيل ورديتك. أنهِ ورديتك أولًا إذا انتهيت من العمل.',
  'Keep the app open on iPhone so your shift is recorded.': 'أبقِ التطبيق مفتوحًا على iPhone ليتم تسجيل ورديتك.',

  // Location off during a shift / visit
  'Location is off': 'الموقع متوقف',
  'Location is off - your shift is not being recorded. Turn it on.': 'الموقع متوقف - لا يتم تسجيل ورديتك. قم بتشغيله.',
  'Location is off - your visit is not being recorded. Turn it on.': 'الموقع متوقف - لا يتم تسجيل زيارتك. قم بتشغيله.',

  // SOS
  'SOS': 'استغاثة',
  'SOS - press and hold for 2 seconds': 'استغاثة - اضغط مطولًا لمدة ثانيتين',
  'Keep holding...': 'استمر بالضغط...',
  'Press and hold for 2 seconds to call for help': 'اضغط مطولًا لمدة ثانيتين لطلب المساعدة',
  'Hold the button for 2 seconds. Nothing is sent until you confirm.': 'اضغط على الزر لمدة ثانيتين. لن يُرسل شيء قبل أن تؤكد.',
  'Send an SOS?': 'إرسال استغاثة؟',
  'Head office is alerted at once with your current location.': 'يتم تنبيه المكتب الرئيسي فورًا بموقعك الحالي.',
  'What is happening? (optional)': 'ماذا يحدث؟ (اختياري)',
  'Send SOS': 'إرسال الاستغاثة',
  'SOS sent at {time}.': 'تم إرسال الاستغاثة الساعة {time}.',
  'SOS sent at {time}': 'تم إرسال الاستغاثة الساعة {time}',
  'SOS waiting to send - saved at {time}': 'الاستغاثة بانتظار الإرسال - حُفظت الساعة {time}',
  'No signal - your SOS is saved and is sent as soon as you are online.': 'لا توجد إشارة - تم حفظ الاستغاثة وسيتم إرسالها فور اتصالك بالإنترنت.',
  'SOS not sent': 'لم يتم إرسال الاستغاثة',
  'The server refused the SOS: {reason}. Call your manager.': 'رفض الخادم الاستغاثة: {reason}. اتصل بمديرك.',
  'Call your manager now.': 'اتصل بمديرك الآن.',
  'Your position is not known yet. Move outside or near a window and try again - or call your manager.':
      'لم يتم تحديد موقعك بعد. اخرج أو اقترب من نافذة وحاول مرة أخرى - أو اتصل بمديرك.',

  // Android notification + reminder
  'ValetFusion - shift in progress': 'ValetFusion - الوردية قيد التشغيل',
  'Your shift is being recorded until you end it.': 'يتم تسجيل ورديتك حتى تنهيها.',
  'Shift reminder': 'تذكير بالوردية',
  'Your shift has been on for {h} hours - end it if you are done.': 'ورديتك قائمة منذ {h} ساعة - أنهِها إذا انتهيت من العمل.',

  // History
  'Shift hours': 'ساعات الوردية',
  'At properties {d}': 'في المواقع {d}',
  'Unknown location {d}': 'موقع غير معروف {d}',
  'No signal {d}': 'بدون إشارة {d}',
  'No signal': 'بدون إشارة',

  // Sign-in refusals
  'This account is linked to another phone': 'هذا الحساب مرتبط بهاتف آخر',
  'Your account can be used on one phone only. Please ask your administrator to reset it, then sign in again.':
      'يمكن استخدام حسابك على هاتف واحد فقط. اطلب من المسؤول إعادة تعيينه ثم سجّل الدخول مرة أخرى.',
  'Please update the app': 'يرجى تحديث التطبيق',
  'This version of ValetFusion is too old to sign in. Update the app from the store, then sign in again.':
      'هذا الإصدار من ValetFusion قديم ولا يمكنه تسجيل الدخول. حدّث التطبيق من المتجر ثم سجّل الدخول مرة أخرى.',
  'Open the store': 'فتح المتجر',
};
