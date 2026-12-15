#!/bin/bash
set -euo pipefail
cd /opt/reviewer
if ! systemctl is-active --quiet nextcloud-review-http; then
    systemd-run --unit=nextcloud-review-http --working-directory=/opt/reviewer/server --setenv=PHP_CLI_SERVER_WORKERS=4 /usr/bin/php -S 127.0.0.1:8080 -t /opt/reviewer/server
fi
cat > capture-review.cjs <<'JS'
const fs = require('fs');
const cp = require('child_process');
const {chromium} = require('playwright');
const root = '/opt/reviewer';
const out = root + '/evidence';
const server = root + '/server';
const password = fs.readFileSync(root + '/password', 'utf8');
const occ = args => cp.execFileSync('php', ['occ', ...args], {
  cwd:server, env:{...process.env, OC_PASS:password}, encoding:'utf8'
});
const zone = `BEGIN:VTIMEZONE
TZID:Europe/Helsinki
BEGIN:STANDARD
DTSTART:16011028T040000
RRULE:FREQ=YEARLY;BYDAY=-1SU;BYMONTH=10
TZOFFSETFROM:+0300
TZOFFSETTO:+0200
END:STANDARD
BEGIN:DAYLIGHT
DTSTART:16010325T030000
RRULE:FREQ=YEARLY;BYDAY=-1SU;BYMONTH=3
TZOFFSETFROM:+0200
TZOFFSETTO:+0300
END:DAYLIGHT
END:VTIMEZONE`;
const utcStamp = date => date.toISOString().replace(/[-:]/g, '').slice(0,15) + 'Z';
const dbRows = pattern => JSON.parse(cp.execFileSync('python3', ['-c',
  'import sqlite3,json,sys; c=sqlite3.connect("file:/opt/reviewer/server/data/nextcloud.db?mode=ro",uri=True); print(json.dumps(c.execute("SELECT uid,notification_date FROM oc_calendar_reminders WHERE uid LIKE ? ORDER BY uid",(sys.argv[1],)).fetchall()))',
  pattern], {encoding:'utf8'}));
async function dav(user, method, path, body, type) {
  const response = await fetch('http://127.0.0.1:8080' + path, {
    method, headers:{Authorization:'Basic ' + Buffer.from(user+':'+password).toString('base64'),
      'Content-Type':type, 'OCS-APIRequest':'true', Accept:'application/json'}, body
  });
  const text = await response.text();
  if (!response.ok) throw Error(`${method} ${path}: ${response.status}: ${text}`);
  return {status:response.status,text};
}
(async()=>{
 fs.mkdirSync(out,{recursive:true});
 const afterUser='review-after-'+Math.floor(Date.now()/1000);
 occ(['user:add','--password-from-env','--display-name=After fix',afterUser]);
 const now = new Date();
 const due = new Date(Math.ceil((Date.now()+5*60000)/60000)*60000);
 const start = new Date(due.getTime()+3600000);
 const localStart = new Date(start.getTime()+7200000);
 const id = Math.floor(Date.now()/1000);
 const result = {pr:'f0f0053f94e41c30db7dd6ad68a905dd858c128c',
   upstream_service:'905defa66c7f099d2c58a2fbacdaf65b949d9f1b',
   started:now.toISOString(), event_start:start.toISOString(), due:due.toISOString(),
   calendar_timezone:'Europe/Helsinki', requests:[], rows:{}, notifications:{},
   note:'Separate test users and identical event inputs. Creation uses each service version; PR service dispatches all scheduled reminders at actual due time. No clocks or database values modified.'};
 for (const [variant,user] of [['before','evidence'],['after',afterUser]]) {
  occ(['user:setting',user,'core','timezone','Europe/Helsinki']);
  fs.copyFileSync(root + (variant==='before'?'/ReminderService.before.php':'/ReminderService.pr.php'),
    server+'/apps/dav/lib/CalDAV/Reminder/ReminderService.php');
  const path = `/remote.php/dav/calendars/${user}/review-${id}/`;
  const xml=`<?xml version="1.0"?><c:mkcalendar xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:set><d:prop><d:displayname>Helsinki review checks</d:displayname><c:calendar-timezone>BEGIN:VCALENDAR
VERSION:2.0
${zone}
END:VCALENDAR</c:calendar-timezone></d:prop></d:set></c:mkcalendar>`;
  const made = await dav(user,'MKCALENDAR',path,xml,'application/xml');
  if(made.status!==201)throw Error('Calendar creation was not 201');
  for (const [key,summary,dtstart,embedded] of [
    ['utc','UTC review reminder','DTSTART:'+utcStamp(start),''],
    ['outlook','Outlook fallback reminder','DTSTART;TZID=FLE Standard Time:'+utcStamp(localStart).slice(0,-1),''],
    ['custom','Custom timezone reminder','DTSTART;TZID=Customized Time Zone:'+utcStamp(localStart).slice(0,-1),
      zone.replace('Europe/Helsinki','Customized Time Zone')]
  ]) {
   const uid=`review-${variant}-${key}-${id}`;
   const event = ['BEGIN:VCALENDAR','VERSION:2.0','PRODID:-//Nextcloud reviewer reproduction//EN',
    embedded,'BEGIN:VEVENT','UID:'+uid,'DTSTAMP:'+utcStamp(now),dtstart,'DURATION:PT1H',
    'SUMMARY:'+summary,'DESCRIPTION:Europe/Helsinki calendar; reminder one hour before.',
    'BEGIN:VALARM','ACTION:DISPLAY','DESCRIPTION:Calendar reminder','TRIGGER:-PT1H',
    'END:VALARM','END:VEVENT','END:VCALENDAR',''].filter((s,i,a)=>s!==''||i===a.length-1).join('\r\n');
   fs.writeFileSync(out+`/${variant}-${key}.ics`,event);
   const put = await dav(user,'PUT',path+key+'.ics',event,'text/calendar');
   if(put.status!==201)throw Error('Event creation was not 201');
   result.requests.push({variant,user,uid,path:path+key+'.ics',status:put.status,dtstart});
  }
  result.rows[variant] = dbRows(`review-${variant}-%-${id}`);
 }
 if(result.rows.before.length!==2 || result.rows.after.length!==3)
   throw Error('Unexpected queued reminder counts: '+JSON.stringify(result.rows));
 for(const variant of ['before','after'])
  if(!result.rows[variant].every(row=>row[1]===due.getTime()/1000))
   throw Error('Reminder due time does not match');
 if(result.rows.before.some(row=>row[0].includes('-utc-')))throw Error('Unexpected UTC before row');
 fs.writeFileSync(out+'/clear-ui-results.json',JSON.stringify(result,null,2));
 const browser = await chromium.launch({executablePath:'/usr/bin/google-chrome',
   args:['--no-sandbox','--disable-dev-shm-usage']});
 try {
  const pages={};
  const contexts={};
  for(const [variant,user] of [['before','evidence'],['after',afterUser]]) {
   const context=await browser.newContext({viewport:{width:1600,height:1200},
     timezoneId:'Europe/Helsinki',locale:'en-US',permissions:['notifications']});
   contexts[variant]=context;
   const page=await context.newPage();
   pages[variant]=page;
   await page.goto('http://127.0.0.1:8080/index.php/login',{waitUntil:'networkidle'});
   await page.locator('input[name="user"]').fill(user);
   await page.locator('input[name="password"]').fill(password);
   await page.locator('button[type="submit"]').click();
   await page.waitForLoadState('networkidle');
   await page.goto('http://127.0.0.1:8080/index.php/apps/calendar/',{waitUntil:'networkidle'});
  }
  const delay=due.getTime()+3000-Date.now();
  if(delay>6*60000)throw Error('Unexpected due-time wait');
  if(delay>0){console.log('WAITING_REAL_TIME',due.toISOString());await new Promise(r=>setTimeout(r,delay));}
  occ(['dav:send-event-reminders']);
  result.dispatch = new Date().toISOString();
  for(const variant of ['before','after']) {
   const response=await contexts[variant].request.get(
     'http://127.0.0.1:8080/ocs/v2.php/apps/notifications/api/v2/notifications?format=json',
     {headers:{'OCS-APIRequest':'true',Accept:'application/json'}});
   if(!response.ok())throw Error('Notifications API failed '+response.status());
   const data=await response.json();
   const notifications=data.ocs.data;
   if(!Array.isArray(notifications))throw Error('Unexpected notification response');
   const subjects=notifications.map(n=>n.subject);
   if(subjects.some(s=>s.includes('UTC review reminder'))!==(variant==='after')
      || !subjects.some(s=>s.includes('Outlook fallback reminder'))
      || !subjects.some(s=>s.includes('Custom timezone reminder')))
     throw Error('Notification mismatch '+JSON.stringify(subjects));
   result.notifications[variant]=data;
   const page=pages[variant];
   await page.reload({waitUntil:'networkidle'});
   await page.getByRole('button',{name:/^Notifications/}).click();
   await page.waitForTimeout(1000);
   const text=await page.locator('body').innerText();
   fs.writeFileSync(out+`/${variant}-notification-panel.txt`,text);
   // No event popup is opened: the notification panel remains unobstructed.
   await page.screenshot({path:out+`/${variant}-notification-panel.png`});
   console.log(variant,JSON.stringify(subjects));
  }
  const page=pages.after;
  for(const [title,name] of [['UTC review reminder','utc-event-configuration'],
      ['Custom timezone reminder','custom-event-configuration']]) {
   await page.goto('http://127.0.0.1:8080/index.php/apps/calendar/',{waitUntil:'networkidle'});
   await page.getByText(title,{exact:true}).first().click();
   await page.waitForTimeout(700);
   await page.screenshot({path:out+'/'+name+'.png'});
   fs.writeFileSync(out+'/'+name+'.txt',await page.locator('body').innerText());
  }
 } finally {await browser.close();}
 fs.writeFileSync(out+'/clear-ui-results.json',JSON.stringify(result,null,2));
 console.log('CLEAR_CALENDAR_UI_COMPLETE');
})().catch(e=>{console.error(e);process.exit(1)});
JS
node capture-review.cjs > /opt/reviewer/capture-review.log 2>&1 || { tail -n 60 /opt/reviewer/capture-review.log; exit 1; }
cat /opt/reviewer/capture-review.log
