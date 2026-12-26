#!/usr/bin/env python3
"""Zero-dependency Apple Music Play History Daily Tracks parser & Reunion store.

Parses official Apple Privacy export archives (outer Part-1 ZIP, inner Apple_Media_Services.zip,
or raw `Apple Music - Play History Daily Tracks.csv`), applies strict audio-only & cross-day
deduplication rules, and stores ONLY sanitized song-level summary entries (zero raw archive,
zero IP/country/device/account identifiers) under `DATA_DIR/reunion/apple_reunion.json`.
"""

from __future__ import annotations

import csv
import datetime as dt
import hashlib
import io
import json
import os
import re
import threading
import unicodedata
import zipfile
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1
MAX_CSV_BYTES = 64 * 1024 * 1024
DAILY_CSV_SUFFIX = "Play History Daily Tracks.csv"

_TRAD_CHARS = (
    "丟並乾亂亙亞佇佈佔併來侖侶侷俁係俔俠俬俱倀倆倈倉個們倖倣倫偉側偵偽傑傖傘備傢傭傯傳傴債傷傾僂僅僇僉僑僕僞僤僥僨僱價儀儂億儈儉儐儔儕儘償優儲儷儸儺儻儼兇兌兒兗內兩"
    "冊冪凈凍凜凱別刪剄則剋剎剗剛剝剮剴創剷劃劇劉劊劌劍劏劑劚勁動勗務勛勝勞勢勣勩勱勳勵勸勻匭匯匱區協卹卻厙厠厭厲厴參叄叢吒吢吳吶呂咷咼員唄唚唸問啓啞啟啢喎喚喨喪喫喬"
    "單喲嗆嗇嗊嗎嗚嗩嗶嘆嘍嘔嘖嘗嘜嘩嘮嘯嘰嘵嘸嘽噁噓噚噝噠噥噦噯噲噴噸噹嚀嚇嚌嚐嚕嚙嚥嚦嚨嚮嚲嚳嚴嚶囀囁囂囅囈囉囍囑囓囪圇國圍園圓圖團垵埡埨埰執堅堊堖堝堯報場塊塋塏"
    "塒塗塚塢塤塵塸塹塿墊墜墠墮墳墶墻墾壇壋壎壓壘壙壚壜壞壟壠壢壩壪壯壺壼壽夠夢夥夾奐奧奩奪奬奮奼妝姊姍姦姪娙娛婁婦婭媧媯媼媽嫋嫗嫵嫻嫿嬀嬃嬈嬋嬌嬙嬝嬡嬤嬪嬰嬸孃孌孫"
    "學孿宮寢實寧審寫寬寵寶尅將專尋對導尷屆屍屓屜屢層屨屬岡峴島峽崍崑崗崙崢崬嵐嵽嶁嶄嶇嶔嶗嶠嶢嶧嶨嶮嶴嶸嶺嶼巋巒巔巖巘巰帥師帳帶幀幃幗幘幟幣幫幬幹幾庫廁廂廄廈廎廚廝"
    "廞廟廠廡廢廣廩廬廳廻弒弔弳張強彄彆彈彌彎彙彞彠彥彿後徑從徠復徬徵徹恆恥悅悞悳悵悶悽惡惱惲惻愛愜愨愴愷愾慄慇態慍慘慚慟慣慤慪慫慮慳慶慼慾憂憊憐憑憒憖憚憤憫憮憲憶懃"
    "懇應懌懍懞懟懣懨懮懲懶懷懸懺懼懾戀戇戔戧戩戰戱戲戶拋挩挾捨捫捲掃掄掗掙掛採揀揚換揮搆損搖搗搥搧搨搵搶搾摀摑摜摟摯摳摶摺摻撈撏撐撓撚撝撟撢撣撥撫撲撳撻撾撿擁擄擇擊"
    "擋擓擔據擠擣擬擯擰擱擲擴擷擺擻擼擾攄攆攏攔攖攙攛攜攝攢攣攤攪攬敗敘敵數斂斃斆斕斬斷於昇時晉晛晝暈暉暐暘暢暫暱曄曆曇曉曏曖曠曨曬書會朧東枒柵桿梔梘梜條梟梲棄棖棗棟"
    "棡棧棲棶椏楊楓楨業極榖榪榮榲榿構槍槓槖槤槧槨槳樁樂樅樑樓標樞樣樸樹樺橈橋機橢橫檁檉檔檜檝檟檢檣檮檯檳檸檻櫃櫍櫓櫚櫛櫝櫞櫟櫥櫧櫨櫪櫫櫬櫱櫳櫸櫺櫻欄權欏欒欓欖欞欵欽"
    "歎歐歛歟歡歲歷歸歿殘殞殤殨殫殮殯殰殲殺殼毀毆毬毿氂氈氌氣氫氬氳氹氾汎汙決沍沒沖況洩洶浹浿涇涼淒淚淥淨淪淵淶淺渙減渢渦測渾湊湋湞湧湯溈準溝溫溮溳溼滄滅滌滎滬滯滲滷"
    "滸滻滾滿漁漊漍漚漢漣漬漲漵漸漿潁潑潔潕潙潛潤潯潰潷潿澀澆澇澐澗澠澤澦澩澫澮澱濁濃濆濕濘濚濜濟濤濫濬濰濱濺濼濾瀂瀅瀆瀇瀉瀋瀏瀕瀘瀝瀟瀠瀦瀧瀨瀰瀲瀾灃灄灑灕灘灝灠灣"
    "灤灧災為烏烴無煉煒煙煢煥煩煬煱熅熒熗熰熱熲熾燀燁燄燈燉燐燒燖燙燜營燦燬燭燴燶燻燼燾燿爍爐爛爭爲爺爾牀牆牋牘牽犖犢犧狀狹狽猙猶猻獁獃獄獅獎獨獪獫獮獰獱獲獵獷獸獺獻"
    "獼玀現琺琿瑋瑒瑣瑤瑩瑪瑯瑲璉璊璕璗璡璣璦璫環璵璽瓅瓊瓏瓔瓚瓛甌甕產産畝畢畫異當疇疊痀痙痠痾瘂瘋瘍瘓瘞瘡瘧瘮瘲瘺瘻療癆癇癉癒癘癟癡癢癤癥癧癩癬癭癮癰癱癲發皁皚皰皸"
    "皺盃盜盞盡監盤盧盪眞眥眾睍睏睜睞睪瞇瞘瞜瞞瞭瞶瞼矓矚矯砲硏硜硤硨硯碩碭碸確碼磑磚磣磧磯磽磾礄礆礎礐礙礡礦礪礫礬礮礱祕祿禍禎禕禡禦禪禮禰禱禿秈稅稈稏稜稟種稱穀穇穌"
    "積穎穠穡穢穩穫穭窩窪窮窯窵窶窺竄竅竇竈竊竪競筆筍筧筴箇箋箎箏箝節範築篋篔篢篤篩篳簀簆簍簞簡簣簫簷簹簽簾籃籌籐籙籛籜籟籠籤籩籪籬籮籲粧粵糝糞糧糰糲糴糶糹糾紀紂紃約"
    "紅紆紇紈紉紋納紐紓純紕紖紗紘紙級紛紜紝紞紡紬紮細紱紲紳紵紹紺紼紿絀終絃組絅絆絎結絕絛絝絞絡絢給絨絪絰統絲絳絶絹絺綁綃綄綆綈綉綌綎綏綐綑經綖綜綝綞綠綡綢綣綧綪綫綬"
    "維綯綰綱網綳綴綵綸綹綺綻綽綾綿緄緇緊緋緑緒緓緔緗緘緙線緝緞締緡緣緦編緩緬緯緱緲練緶緹緻縈縉縊縋縐縑縕縗縛縝縞縟縣縧縫縭縮縯縱縲縳縴縵縶縷縹總績繃繅繆繒織繕繚繞繡"
    "繢繩繪繫繭繮繯繰繳繶繸繹繻繼繽繾繿纁纆纈纊續纍纏纓纔纕纖纘纜缽罃罈罌罎罣罰罵罷羅羆羈羋羣羥羨義羶習翫翬翹翺翽耬耮聖聞聯聰聲聳聵聶職聹聽聾肅脅脈脛脣脫脹腎腖腡腦腫"
    "腳腸膃膕膚膞膠膢膩膽膾膿臉臍臏臘臚臟臠臢臥臨臺與興舉舊舖艙艤艦艫艱艷芻苎苧茲荊荳莊莖莢莧菓華菸萇萊萬萵葉葒著葤葦葯葷蒍蒐蒓蒔蒞蒼蓀蓆蓋蓮蓯蓽蔄蔔蔞蔣蔥蔦蔭蔴蔿蕁"
    "蕆蕎蕒蕓蕕蕘蕢蕩蕪蕭蕷薀薈薊薌薑薔薘薟薦薩薳薴薺藉藍藎藝藥藪藭藴藶藷藹藺蘀蘄蘆蘇蘊蘋蘚蘞蘢蘭蘺蘿虆虉處虛虜號虧虯蛺蛻蜆蝀蝕蝟蝦蝨蝸螄螞螢螮螻螿蟄蟈蟎蟣蟬蟯蟲蟶蟻"
    "蠅蠆蠍蠐蠑蠔蠟蠣蠧蠨蠱蠶蠻衆衊術衚衛衝袞袴裊裏補裝裡製複褌褘褲褳褸褻襀襇襏襖襝襠襤襪襬襯襲襴覈見覎規覓視覘覡覥覦親覬覯覲覷覺覽覿觀觴觶觸訁訂訃計訊訌討訏訐訒訓訕"
    "訖託記訛訝訟訢訣訥訩訪設許訴訶診註証詁詆詎詐詒詔評詖詗詘詛詝詞詠詡詢詣試詩詪詫詬詭詮詰話該詳詵詷詼詿誄誅誆誇誌認誑誒誕誘誚語誠誡誣誤誥誦誨說説誰課誶誹誼誾調諂諄"
    "談諉請諍諏諑諒諓論諗諛諜諝諞諟諡諢諤諦諧諫諭諮諱諲諳諴諶諷諸諺諼諾謀謁謂謄謅謊謎謏謐謔謖謗謙謚講謝謠謡謨謫謬謭謳謹謾譁譅證譎譏譓譖識譙譚譜譞譟譫譯議譴護譸譽譾讀"
    "變讋讌讎讒讓讕讖讚讜讞豈豎豐豔豬豶貍貓貙貝貞貟負財貢貧貨販貪貫責貯貰貲貳貴貶買貸貺費貼貽貿賀賁賂賃賄賅資賈賊賑賒賓賕賙賚賜賞賠賡賢賣賤賦賧質賫賬賭賰賴賵賸賺賻購"
    "賽賾贄贅贇贈贊贋贍贏贐贓贔贖贗贛贜赬趕趙趨趲跡跤跼踐踡踰踴蹌蹕蹟蹣蹤蹧蹺躂躉躊躋躍躑躒躓躕躚躡躥躦躪軀車軋軌軍軏軑軒軔軛軝軟軤軫軲軸軹軺軻軼軾較輄輅輇輈載輊輋輒"
    "輓輔輕輗輛輜輝輞輟輥輦輩輪輬輮輯輳輶輸輻輾輿轀轂轄轅轆轉轍轎轔轝轟轡轢轤辦辭辮辯農迴逕這連週進遊運過達違遙遜遞遠適遯遲遷選遺遼邁還邇邊邏邐郟郵鄆鄉鄒鄔鄖鄧鄩鄭鄰"
    "鄲鄳鄴鄶鄺酇酈醃醖醜醞醫醬醱醲醼釀釁釃釅釋釐釒釓釔釕釗釘釙針釣釤釦釧釩釴釵釷釹釺釿鈀鈁鈃鈄鈇鈈鈉鈍鈎鈐鈑鈒鈔鈕鈞鈣鈥鈦鈧鈮鈰鈳鈴鈷鈸鈹鈺鈽鈾鈿鉀鉅鉈鉉鉊鉋鉍鉑鉕"
    "鉗鉚鉛鉝鉞鉢鉤鉥鉦鉧鉨鉬鉭鉮鉶鉷鉸鉺鉻鉿銀銃銅銈銍銑銓銖銘銚銛銜銠銣銥銦銨銩銪銫銬銱銲銳銶銷銹銻銼鋁鋃鋅鋇鋌鋏鋐鋒鋗鋙鋝鋟鋣鋤鋥鋦鋨鋩鋪鋭鋮鋯鋰鋱鋶鋸鋹鋼錀錁錄"
    "錆錇錈錏錐錒錕錘錙錚錛錞錟錠錡錢錤錦錨錩錫錮錯録錳錶錸鍀鍁鍃鍆鍇鍈鍊鍋鍍鍔鍘鍚鍛鍠鍤鍥鍩鍬鍭鍰鍵鍶鍺鍾鎂鎄鎇鎊鎓鎔鎖鎗鎘鎚鎛鎝鎡鎢鎣鎦鎧鎩鎪鎬鎮鎰鎲鎳鎵鎶鎸鎿鏃"
    "鏇鏈鏌鏍鏏鏐鏑鏗鏘鏜鏝鏞鏟鏡鏢鏤鏨鏰鏵鏷鏹鏺鏻鏽鐃鐄鐇鐋鐍鐏鐐鐒鐓鐔鐘鐙鐝鐠鐦鐧鐨鐩鐫鐮鐯鐲鐳鐵鐶鐸鐺鐽鐿鑄鑈鑊鑌鑑鑒鑔鑕鑞鑠鑣鑥鑪鑭鑰鑱鑲鑷鑹鑼鑽鑾鑿钁長門閂"
    "閃閆閈閉開閌閎閏閑閒間閔閘閡関閣閥閧閨閩閫閬閭閱閲閶閹閻閼閽閾閿闃闆闇闈闉闊闋闌闍闐闑闒闓闔闕闖闘關闞闠闡闢闤闥阨阪陘陝陞陣陰陳陸陽隄隉隊階隑隕際隤隨險隮隱隴隸"
    "隻雋雖雙雛雜雞離難雲電霑霢霧霽靂靄靆靈靉靚靜靦靨靷鞀鞏鞝鞽韁韃韉韋韌韍韓韙韜韞韡韮韻響頁頂頃項順頇須頊頌頍頎頏預頑頒頓頔頗領頜頠頡頤頦頫頭頮頰頲頴頵頷頸頹頻頽顆"
    "題額顎顏顒顓顔顗願顙顛類顢顥顧顫顬顯顰顱顳顴風颭颮颯颱颳颶颸颺颻颼飀飄飆飈飛飠飢飣飥飩飪飫飭飯飲飴飼飽飾飿餃餄餅餉養餌餎餏餑餒餓餕餖餗餘餚餛餜餞餡館餬餱餳餵餶餷"
    "餺餼餽餾餿饁饃饅饈饉饊饋饌饑饒饗饘饜饞饢馬馭馮馱馳馴馹馼駁駃駉駐駑駒駓駔駕駘駙駛駝駟駡駢駪駭駰駱駸駼駿騁騂騄騅騊騌騍騎騏騑騖騙騞騠騤騧騫騭騮騰騱騵騶騷騸騾驀驁驂"
    "驃驄驅驊驌驍驎驏驕驗驚驛驟驢驤驥驦驪驫骯髏髒體髕髖髮鬀鬆鬍鬚鬢鬥鬧鬨鬩鬭鬮鬱鬹魎魘魚魛魢魨魯魴魷魺鮀鮁鮃鮆鮈鮊鮋鮍鮎鮐鮑鮒鮓鮚鮜鮝鮞鮟鮠鮡鮣鮦鮪鮫鮭鮮鮳鮶鮸鮺鯀"
    "鯁鯇鯉鯊鯒鯔鯕鯖鯛鯝鯡鯢鯤鯧鯨鯪鯫鯰鯴鯷鯻鯽鯿鰁鰂鰃鰆鰈鰉鰊鰍鰏鰐鰒鰓鰜鰟鰠鰣鰤鰥鰧鰨鰩鰭鰮鰱鰲鰳鰵鰶鰷鰹鰺鰻鰼鰾鱀鱂鱅鱇鱈鱉鱒鱔鱖鱗鱘鱚鱝鱟鱠鱣鱤鱧鱨鱭鱯鱲鱷"
    "鱸鱺鳥鳧鳩鳬鳲鳳鳴鳶鳾鴆鴇鴉鴒鴕鴛鴝鴞鴟鴣鴦鴨鴯鴰鴴鴷鴻鴿鵁鵂鵃鵏鵐鵑鵒鵓鵜鵝鵟鵠鵡鵪鵬鵮鵯鵲鵷鵾鶄鶇鶉鶊鶓鶖鶘鶚鶠鶡鶥鶩鶪鶬鶯鶱鶲鶴鶹鶺鶻鶼鷀鷁鷂鷄鷈鷊鷓鷖鷗"
    "鷙鷚鷟鷥鷦鷫鷭鷯鷲鷳鷸鷹鷺鷽鷿鸂鸇鸌鸏鸑鸕鸘鸚鸛鸝鸞鹵鹹鹺鹼鹽麗麤麥麩麯麴麵麼麽黃黌點黨黲黴黶黷黽黿鼇鼈鼉鼕鼴齊齋齎齏齒齔齕齗齘齙齜齟齠齡齣齦齧齩齪齬齮齯齲齶齷"
    "齼龍龎龐龑龔龕龜"
)
_SIMP_CHARS = (
    "丢并干乱亘亚伫布占并来仑侣局俣系伣侠私具伥俩俫仓个们幸仿伦伟侧侦伪杰伧伞备家佣偬传伛债伤倾偻仅戮佥侨仆伪𫢸侥偾雇价仪侬亿侩俭傧俦侪尽偿优储俪㑩傩傥俨凶兑儿兖内两"
    "册幂净冻凛凯别删刭则克刹刬刚剥剐剀创铲划剧刘刽刿剑㓥剂㔉劲动勖务勋胜劳势𪟝勚劢勋励劝匀匦汇匮区协恤却厍厕厌厉厣参叁丛咤吣吴呐吕啕呙员呗吣念问启哑启唡㖞唤亮丧吃乔"
    "单哟呛啬唝吗呜唢哔叹喽呕啧尝唛哗唠啸叽哓呒啴𫫇嘘㖊咝哒哝哕嗳哙喷吨当咛吓哜尝噜啮咽呖咙向亸喾严嘤啭嗫嚣冁呓啰禧嘱啮囱囵国围园圆图团埯垭𫭢采执坚垩垴埚尧报场块茔垲"
    "埘涂冢坞埙尘𫭟堑𪣻垫坠𫮃堕坟垯墙垦坛垱埙压垒圹垆坛坏垄垅坜坝塆壮壶壸寿够梦伙夹奂奥奁夺奖奋姹妆姐姗奸侄𫰛娱娄妇娅娲妫媪妈袅妪妩娴婳妫媭娆婵娇嫱袅嫒嬷嫔婴婶娘娈孙"
    "学孪宫寝实宁审写宽宠宝克将专寻对导尴届尸屃屉屡层屦属冈岘岛峡崃昆岗仑峥岽岚𫶇嵝崭岖嵚崂峤峣峄峃崄岙嵘岭屿岿峦巅岩𪩘巯帅师帐带帧帏帼帻帜币帮帱干几库厕厢厩厦庼厨厮"
    "𫷷庙厂庑废广廪庐厅回弑吊弪张强𫸩别弹弥弯汇彝彟彦佛后径从徕复彷征彻恒耻悦悮德怅闷凄恶恼恽恻爱惬悫怆恺忾栗殷态愠惨惭恸惯悫怄怂虑悭庆戚欲忧惫怜凭愦慭惮愤悯怃宪忆勤"
    "恳应怿懔蒙怼懑恹忧惩懒怀悬忏惧慑恋戆戋戗戬战戯戏户抛捝挟舍扪卷扫抡挜挣挂采拣扬换挥构损摇捣捶扇拓揾抢榨捂掴掼搂挚抠抟折掺捞挦撑挠捻㧑挢掸掸拨抚扑揿挞挝捡拥掳择击"
    "挡㧟担据挤捣拟摈拧搁掷扩撷摆擞撸扰摅撵拢拦撄搀撺携摄攒挛摊搅揽败叙敌数敛毙敩斓斩断于升时晋𬀪昼晕晖𬀩旸畅暂昵晔历昙晓向暧旷昽晒书会胧东丫栅杆栀枧𬂩条枭棁弃枨枣栋"
    "㭎栈栖梾桠杨枫桢业极谷杩荣榅桤构枪杠橐梿椠椁桨桩乐枞梁楼标枢样朴树桦桡桥机椭横檩柽档桧楫槚检樯梼台槟柠槛柜𬃊橹榈栉椟橼栎橱槠栌枥橥榇蘖栊榉棂樱栏权椤栾𣗋榄棂款钦"
    "叹欧敛欤欢岁历归殁残殒殇㱮殚殓殡㱩歼杀壳毁殴球毵牦毡氇气氢氩氲凼泛泛污决冱没冲况泄汹浃𬇙泾凉凄泪渌净沦渊涞浅涣减沨涡测浑凑𣲗浈涌汤沩准沟温浉涢湿沧灭涤荥沪滞渗卤"
    "浒浐滚满渔溇𬇹沤汉涟渍涨溆渐浆颍泼洁𣲘沩潜润浔溃滗涠涩浇涝沄涧渑泽滪泶𬇕浍淀浊浓𣸣湿泞溁浕济涛滥浚潍滨溅泺滤澛滢渎㲿泻沈浏濒泸沥潇潆潴泷濑弥潋澜沣滠洒漓滩灏漤湾"
    "滦滟灾为乌烃无炼炜烟茕焕烦炀㶽煴荧炝𬉼热颎炽𬊤烨焰灯炖磷烧𬊈烫焖营灿毁烛烩㶶熏烬焘耀烁炉烂争为爷尔床墙笺牍牵荦犊牺状狭狈狰犹狲犸呆狱狮奖独狯猃狝狞㺍获猎犷兽獭献"
    "猕猡现珐珲玮玚琐瑶莹玛琅玱琏𫞩𬍤𬍡琎玑瑷珰环玙玺𬍛琼珑璎瓒𤩽瓯瓮产产亩毕画异当畴叠佝痉酸疴痖疯疡痪瘗疮疟瘆疭瘘瘘疗痨痫瘅愈疠瘪痴痒疖症疬癞癣瘿瘾痈瘫癫发皂皑疱皲"
    "皱杯盗盏尽监盘卢荡真眦众𪾢困睁睐睾眯眍䁖瞒了瞆睑眬瞩矫炮研硁硖砗砚硕砀砜确码硙砖碜碛矶硗䃅硚硷础𬒈碍礴矿砺砾矾炮砻秘禄祸祯祎祃御禅礼祢祷秃籼税秆䅉棱禀种称谷䅟稣"
    "积颖秾穑秽稳获稆窝洼穷窑窎窭窥窜窍窦灶窃竖竞笔笋笕䇲个笺篪筝钳节范筑箧筼𬕂笃筛筚箦筘篓箪简篑箫檐筜签帘篮筹藤箓篯箨籁笼签笾簖篱箩吁妆粤糁粪粮团粝籴粜纟纠纪纣𬘓约"
    "红纡纥纨纫纹纳纽纾纯纰纼纱纮纸级纷纭纴𬘘纺䌷扎细绂绁绅纻绍绀绋绐绌终弦组䌹绊绗结绝绦绔绞络绚给绒𬘡绖统丝绛绝绢𫄨绑绡𬘫绠绨绣绤𬘩绥䌼捆经𫄧综𬘭缍绿𫟅绸绻𬘯𬘬线绶"
    "维绹绾纲网绷缀彩纶绺绮绽绰绫绵绲缁紧绯绿绪绬绱缃缄缂线缉缎缔缗缘缌编缓缅纬缑缈练缏缇致萦缙缢缒绉缣缊缞缚缜缟缛县绦缝缡缩𬙂纵缧䌸纤缦絷缕缥总绩绷缫缪缯织缮缭绕绣"
    "缋绳绘系茧缰缳缲缴𫄷䍁绎𦈡继缤缱䍀𫄸𬙊缬纩续累缠缨才𬙋纤缵缆钵䓨坛罂坛挂罚骂罢罗罴羁芈群羟羡义膻习玩翚翘翱翙耧耢圣闻联聪声耸聩聂职聍听聋肃胁脉胫唇脱胀肾胨脶脑肿"
    "脚肠腽腘肤䏝胶𦝼腻胆脍脓脸脐膑腊胪脏脔臜卧临台与兴举旧铺舱舣舰舻艰艳刍苧苎兹荆豆庄茎荚苋果华烟苌莱万莴叶荭着荮苇药荤𫇭搜莼莳莅苍荪席盖莲苁荜𬜬卜蒌蒋葱茑荫麻𫇭荨"
    "蒇荞荬芸莸荛蒉荡芜萧蓣蕰荟蓟芗姜蔷荙莶荐萨䓕苧荠借蓝荩艺药薮䓖蕴苈薯蔼蔺萚蕲芦苏蕴苹藓蔹茏兰蓠萝蔂𬟁处虚虏号亏虬蛱蜕蚬𬟽蚀猬虾虱蜗蛳蚂萤䗖蝼螀蛰蝈螨虮蝉蛲虫蛏蚁"
    "蝇虿蝎蛴蝾蚝蜡蛎蠹蟏蛊蚕蛮众蔑术胡卫冲衮绔袅里补装里制复裈袆裤裢褛亵𫌀裥袯袄裣裆褴袜䙓衬袭襕核见觃规觅视觇觋觍觎亲觊觏觐觑觉览觌观觞觯触讠订讣计讯讧讨𬣙讦讱训讪"
    "讫托记讹讶讼䜣诀讷讻访设许诉诃诊注证诂诋讵诈诒诏评诐诇诎诅𬣞词咏诩询诣试诗𬣳诧诟诡诠诘话该详诜𫍣诙诖诔诛诓夸志认诳诶诞诱诮语诚诫诬误诰诵诲说说谁课谇诽谊訚调谄谆"
    "谈诿请诤诹诼谅𬣡论谂谀谍谞谝𬤊谥诨谔谛谐谏谕谘讳𬤇谙𫍯谌讽诸谚谖诺谋谒谓誊诌谎谜𫍲谧谑谡谤谦谥讲谢谣谣谟谪谬谫讴谨谩哗䜧证谲讥𬤝谮识谯谭谱𫍽噪谵译议谴护诪誉谫读"
    "变詟䜩雠谗让谰谶赞谠谳岂竖丰艳猪豮狸猫䝙贝贞贠负财贡贫货贩贪贯责贮贳赀贰贵贬买贷贶费贴贻贸贺贲赂赁贿赅资贾贼赈赊宾赇赒赉赐赏赔赓贤卖贱赋赕质赍账赌䞐赖赗剩赚赙购"
    "赛赜贽赘赟赠赞赝赡赢赆赃赑赎赝赣赃赪赶赵趋趱迹交局践蜷逾踊跄跸迹蹒踪糟跷跶趸踌跻跃踯跞踬蹰跹蹑蹿躜躏躯车轧轨军𫐄轪轩轫轭𬨂软轷轸轱轴轵轺轲轶轼较𨐈辂辁辀载轾𪨶辄"
    "挽辅轻𫐐辆辎辉辋辍辊辇辈轮辌𫐓辑辏𬨎输辐辗舆辒毂辖辕辘转辙轿辚舆轰辔轹轳办辞辫辩农回迳这连周进游运过达违遥逊递远适遁迟迁选遗辽迈还迩边逻逦郏邮郓乡邹邬郧邓𬩽郑邻"
    "郸𫑡邺郐邝酂郦腌酝丑酝医酱酦𬪩宴酿衅酾酽释厘钅钆钇钌钊钉钋针钓钐扣钏钒𬬩钗钍钕钎𬬱钯钫钘钭𫓧钚钠钝钩钤钣钑钞钮钧钙钬钛钪铌铈钶铃钴钹铍钰钸铀钿钾钜铊铉𬬿铇铋铂钷"
    "钳铆铅𫟷钺钵钩𬬸钲𬭁鿭钼钽𬬹铏𫟹铰铒铬铪银铳铜𫓯铚铣铨铢铭铫铦衔铑铷铱铟铵铥铕铯铐铞焊锐𨱇销锈锑锉铝锒锌钡铤铗𬭎锋𫓶铻锊锓铘锄锃锔锇铓铺锐铖锆锂铽锍锯𬬮钢𬬭锞录"
    "锖锫锩铔锥锕锟锤锱铮锛𬭚锬锭锜钱𫓹锦锚锠锡锢错录锰表铼锝锨锪钔锴锳炼锅镀锷铡钖锻锽锸锲锘锹𬭤锾键锶锗钟镁锿镅镑𬭩镕锁枪镉锤镈𨱏镃钨蓥镏铠铩锼镐镇镒镋镍镓鿔镌镎镞"
    "镟链镆镙𬭬镠镝铿锵镗镘镛铲镜镖镂錾镚铧镤镪䥽𬭸锈铙𨱑𫔍铴𫔎𨱔镣铹镦镡钟镫镢镨锎锏镄𬭼镌镰䦃镯镭铁镮铎铛𫟼镱铸鿭镬镔鉴鉴镲锧镴铄镳镥𬬻镧钥镵镶镊镩锣钻銮凿䦆长门闩"
    "闪闫闬闭开闶闳闰闲闲间闵闸阂关阁阀哄闺闽阃阆闾阅阅阊阉阎阏阍阈阌阒板暗闱𬮱阔阕阑阇阗𫔶阘闿阖阙闯斗关阚阓阐辟阛闼厄坂陉陕升阵阴陈陆阳堤陧队阶𬮿陨际𬯎随险𬯀隐陇隶"
    "只隽虽双雏杂鸡离难云电沾霡雾霁雳霭叇灵叆靓静腼靥纼鼗巩绱鞒缰鞑鞯韦韧韨韩韪韬韫𮧵韭韵响页顶顷项顺顸须顼颂𫠆颀颃预顽颁顿𬱖颇领颌𬱟颉颐颏𫖯头颒颊颋颕𫖳颔颈颓频颓颗"
    "题额颚颜颙颛颜𫖮愿颡颠类颟颢顾颤颥显颦颅颞颧风飐飑飒台刮飓飔飏飖飕飗飘飙飚飞饣饥饤饦饨饪饫饬饭饮饴饲饱饰饳饺饸饼饷养饵饹饻饽馁饿馂饾𫗧余肴馄馃饯馅馆糊糇饧喂馉馇"
    "馎饩馈馏馊馌馍馒馐馑馓馈馔饥饶飨𫗴餍馋馕马驭冯驮驰驯驲𫘜驳𫘝𬳶驻驽驹𬳵驵驾骀驸驶驼驷骂骈𬳽骇骃骆骎𬳿骏骋骍𫘧骓𫘦骔骒骑骐𬴂骛骗𬴃𫘨骙䯄骞骘骝腾𫘬𫘪驺骚骟骡蓦骜骖"
    "骠骢驱骅骕骁𬴊骣骄验惊驿骤驴骧骥骦骊骉肮髅脏体髌髋发剃松胡须鬓斗闹哄阋斗阄郁鬶魉魇鱼鱽鱾鲀鲁鲂鱿鲄𬶍鲅鲆𫚖𬶋鲌鲉鲏鲇鲐鲍鲋鲊鲒鲘鲞鲕𩽾𬶏𬶐䲟鲖鲔鲛鲑鲜鲓鲪𩾃鲝鲧"
    "鲠鲩鲤鲨鲬鲻鲯鲭鲷鲴鲱鲵鲲鲳鲸鲮鲰鲶鲺鳀𬶟鲫鳊鳈鲗鳂䲠鲽鳇𬶠鳅鲾鳄鳆鳃鳒鳑鳋鲥𫚕鳏䲢鳎鳐鳍鳁鲢鳌鳓鳘𬶭鲦鲣鲹鳗鳛鳔𬶨鳉鳙𩾌鳕鳖鳟鳝鳜鳞鲟𬶮鲼鲎鲙鳣鳡鳢鲿鲚鳠𫚭鳄"
    "鲈鲡鸟凫鸠凫鸤凤鸣鸢䴓鸩鸨鸦鸰鸵鸳鸲鸮鸱鸪鸯鸭鸸鸹鸻䴕鸿鸽䴔鸺鸼𬷕鹀鹃鹆鹁鹈鹅𫛭鹄鹉鹌鹏鹐鹎鹊鹓鹍䴖鸫鹑鹒鹋鹙鹕鹗𬸘鹖鹛鹜䴗鸧莺𬸣鹟鹤鹠鹡鹘鹣鹚鹢鹞鸡䴘鹝鹧鹥鸥"
    "鸷鹨𬸦鸶鹪鹔𬸪鹩鹫鹇鹬鹰鹭鸴䴙㶉鹯鹱鹲𬸚鸬鹴鹦鹳鹂鸾卤咸鹾碱盐丽粗麦麸曲麹面么么黄黉点党黪霉黡黩黾鼋鳌鳖鼍冬鼹齐斋赍齑齿龀龁龂𬹼龅龇龃龆龄出龈啮咬龊龉𬺈𫠜龋腭龌"
    "𬺓龙厐庞䶮龚龛龟"
)

_T2S_TRANS = str.maketrans(_TRAD_CHARS, _SIMP_CHARS)
_SPACE_RE = re.compile(r"\s+")


def _utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def normalize_reunion_text(text: str | None) -> str:
    if not text:
        return ""
    s = unicodedata.normalize("NFKC", text)
    s = (
        s.replace("’", "'")
        .replace("‘", "'")
        .replace("`", "'")
        .replace("“", '"')
        .replace("”", '"')
    )
    s = s.translate(_T2S_TRANS)
    s = _SPACE_RE.sub(" ", s).strip().lower()
    return s


def _read_zip_member_bounded(zf: zipfile.ZipFile, info: zipfile.ZipInfo, max_bytes: int) -> bytes:
    if info.file_size > max_bytes:
        raise ValueError(f"压缩包内文件过大（超过 {max_bytes // (1024 * 1024)} MB 限制）")
    chunks: list[bytes] = []
    total = 0
    with zf.open(info, "r") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise ValueError(f"解压后文件超过 {max_bytes // (1024 * 1024)} MB 限制")
            chunks.append(chunk)
    return b"".join(chunks)


def extract_daily_csv_bytes(raw_bytes: bytes, source_name: str = "") -> tuple[str, bytes]:
    """Accepts outer Apple ZIP, inner Apple_Media_Services.zip, or raw Daily Tracks CSV."""
    if not raw_bytes:
        raise ValueError("上传文件为空。")

    if raw_bytes[:4] == b"PK\x03\x04":
        try:
            outer = zipfile.ZipFile(io.BytesIO(raw_bytes), "r")
        except zipfile.BadZipFile as exc:
            raise ValueError("无法打开 ZIP 压缩包，请确认文件完整。") from exc
        with outer:
            for info in outer.infolist():
                if info.is_dir():
                    continue
                if info.filename.endswith(DAILY_CSV_SUFFIX):
                    return info.filename, _read_zip_member_bounded(outer, info, MAX_CSV_BYTES)
            for info in outer.infolist():
                if info.is_dir() or not info.filename.lower().endswith(".zip"):
                    continue
                inner_bytes = _read_zip_member_bounded(outer, info, MAX_CSV_BYTES * 2)
                try:
                    inner = zipfile.ZipFile(io.BytesIO(inner_bytes), "r")
                except zipfile.BadZipFile:
                    continue
                with inner:
                    for inner_info in inner.infolist():
                        if inner_info.is_dir():
                            continue
                        if inner_info.filename.endswith(DAILY_CSV_SUFFIX):
                            return (
                                f"{info.filename} :: {inner_info.filename}",
                                _read_zip_member_bounded(inner, inner_info, MAX_CSV_BYTES),
                            )
        raise ValueError(
            "未在压缩包中找到「Play History Daily Tracks.csv」，请上传包含 Apple Music 播放日表的第 1 卷压缩包或直接上传该 CSV。"
        )

    if len(raw_bytes) > MAX_CSV_BYTES:
        raise ValueError(f"CSV 文件超过 {MAX_CSV_BYTES // (1024 * 1024)} MB 限制。")
    return source_name or DAILY_CSV_SUFFIX, raw_bytes


def parse_apple_daily_tracks(raw_bytes: bytes, source_name: str = "") -> dict[str, Any]:
    """Parse Apple Music Play History Daily Tracks into sanitized Reunion entries."""
    resolved_source, csv_bytes = extract_daily_csv_bytes(raw_bytes, source_name=source_name)
    text = csv_bytes.decode("utf-8-sig", errors="replace")
    reader = csv.DictReader(io.StringIO(text))
    headers = set(reader.fieldnames or [])
    required = {"Media type", "Date Played", "Play Count", "Track Description"}
    missing = required - headers
    if missing:
        raise ValueError(
            f"文件缺少必需表头（{', '.join(sorted(missing))}），请确认上传的是「Apple Music - Play History Daily Tracks.csv」。"
        )

    groups: dict[tuple[str, str], dict[str, Any]] = defaultdict(
        lambda: {
            "raw_artist": Counter(),
            "raw_title": Counter(),
            "track_ids": set(),
            "total_plays": 0,
            "all_dates": set(),
            "qual_plays": 0,
            "qual_dates": set(),
            "ignore_true": False,
            "blank_ignore_rows": 0,
        }
    )

    total_rows = 0
    audio_rows = 0
    skipped_non_audio = 0
    skipped_malformed = 0
    min_date = "99999999"
    max_date = ""

    for row in reader:
        total_rows += 1
        media_type = (row.get("Media type") or "").strip().upper()
        if media_type != "AUDIO":
            skipped_non_audio += 1
            continue
        audio_rows += 1

        desc = (row.get("Track Description") or "").strip()
        if " - " not in desc:
            skipped_malformed += 1
            continue
        artist_raw, title_raw = desc.split(" - ", 1)
        artist_raw = artist_raw.strip()
        title_raw = title_raw.strip()
        norm_artist = normalize_reunion_text(artist_raw)
        norm_title = normalize_reunion_text(title_raw)
        if not norm_artist or not norm_title:
            skipped_malformed += 1
            continue

        date_str = (row.get("Date Played") or "").strip()
        if len(date_str) == 8 and date_str.isdigit():
            if date_str < min_date:
                min_date = date_str
            if date_str > max_date:
                max_date = date_str
        else:
            date_str = ""

        try:
            play_count = int(float((row.get("Play Count") or "0").strip() or "0"))
        except ValueError:
            play_count = 0

        g = groups[(norm_artist, norm_title)]
        g["raw_artist"][artist_raw] += 1
        g["raw_title"][title_raw] += 1
        tid = (row.get("Track Identifier") or "").strip()
        if tid:
            g["track_ids"].add(tid)

        ign = (row.get("Ignore For Recommendations") or "").strip().lower()
        if ign == "true":
            g["ignore_true"] = True
        elif ign == "":
            g["blank_ignore_rows"] += 1

        if play_count > 0:
            g["total_plays"] += play_count
            if date_str:
                g["all_dates"].add(date_str)
            if ign == "false":
                g["qual_plays"] += play_count
                if date_str:
                    g["qual_dates"].add(date_str)

    if audio_rows == 0 or not max_date:
        raise ValueError("未在日表中解析到有效的音频播放记录。")

    max_dt = dt.datetime.strptime(max_date, "%Y%m%d")
    cutoff_90d = (max_dt - dt.timedelta(days=90)).strftime("%Y%m%d")

    entries: list[dict[str, Any]] = []
    ignored_count = 0
    recent_90d_excluded = 0
    under_3_days_excluded = 0

    for (norm_artist, norm_title), g in groups.items():
        if g["total_plays"] <= 0:
            continue
        if g["ignore_true"]:
            ignored_count += 1
            continue
        qual_days = len(g["qual_dates"])
        if qual_days < 3:
            under_3_days_excluded += 1
            continue
        last_any = max(g["all_dates"]) if g["all_dates"] else ""
        if not last_any or last_any > cutoff_90d:
            recent_90d_excluded += 1
            continue

        last_qual = max(g["qual_dates"])
        display_artist = g["raw_artist"].most_common(1)[0][0]
        display_title = g["raw_title"].most_common(1)[0][0]
        qual_dates_iso = [
            f"{d[:4]}-{d[4:6]}-{d[6:8]}"
            for d in sorted(g["qual_dates"])
            if len(d) == 8
        ]
        entries.append(
            {
                "normArtist": norm_artist,
                "normTitle": norm_title,
                "displayArtist": display_artist,
                "displayTitle": display_title,
                "qualifyingDays": qual_days,
                "qualifyingPlays": g["qual_plays"],
                "qualifyingDates": qual_dates_iso,
                "totalDays": len(g["all_dates"]),
                "totalPlays": g["total_plays"],
                "lastQualifyingDate": f"{last_qual[:4]}-{last_qual[4:6]}-{last_qual[6:8]}",
                "lastPlayedDate": f"{last_any[:4]}-{last_any[4:6]}-{last_any[6:8]}",
                "appleTrackIDCount": len(g["track_ids"]),
            }
        )

    entries.sort(
        key=lambda e: (
            -e["qualifyingDays"],
            -int(e["lastQualifyingDate"].replace("-", "")),
            e["normArtist"],
            e["normTitle"],
        )
    )

    def _fmt_date(d: str) -> str:
        return f"{d[:4]}-{d[4:6]}-{d[6:8]}" if len(d) == 8 else d

    return {
        "schemaVersion": SCHEMA_VERSION,
        "sourceFile": source_name or resolved_source,
        "dateRange": {
            "min": _fmt_date(min_date if min_date != "99999999" else max_date),
            "max": _fmt_date(max_date),
            "cutoff90d": _fmt_date(cutoff_90d),
        },
        "stats": {
            "totalRows": total_rows,
            "audioRows": audio_rows,
            "skippedNonAudio": skipped_non_audio,
            "skippedMalformed": skipped_malformed,
            "uniqueSongs": len(groups),
            "ignoredExcluded": ignored_count,
            "under3DaysExcluded": under_3_days_excluded,
            "recent90dExcluded": recent_90d_excluded,
            "qualifyingCount": len(entries),
        },
        "entries": entries,
    }


class AppleReunionStore:
    """Thread-safe atomic storage for sanitized Apple Music reunion history."""

    def __init__(self, data_dir: Path) -> None:
        self._data_dir = Path(data_dir)
        self._lock = threading.Lock()
        self._cached_payload: dict[str, Any] | None = None

    @property
    def reunion_dir(self) -> Path:
        return self._data_dir / "reunion"

    @property
    def payload_path(self) -> Path:
        return self.reunion_dir / "apple_reunion.json"

    def import_bytes(self, raw_bytes: bytes, source_name: str = "") -> dict[str, Any]:
        parsed = parse_apple_daily_tracks(raw_bytes, source_name=source_name)
        imported_at = _utc_now_iso()
        entries_digest = hashlib.sha256(
            json.dumps(parsed["entries"], ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        snapshot_id = f"reunion-{imported_at.replace(':', '').replace('-', '')}-{entries_digest[:8]}"

        payload: dict[str, Any] = {
            "status": "ok",
            "schemaVersion": SCHEMA_VERSION,
            "snapshotID": snapshot_id,
            "importedAt": imported_at,
            "sha256": entries_digest,
            "sourceFile": parsed["sourceFile"],
            "dateRange": parsed["dateRange"],
            "stats": parsed["stats"],
            "entries": parsed["entries"],
        }
        encoded = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")

        with self._lock:
            self.reunion_dir.mkdir(parents=True, exist_ok=True)
            tmp = self.reunion_dir / f".apple_reunion.{snapshot_id}.tmp"
            try:
                tmp.write_bytes(encoded)
                os.replace(tmp, self.payload_path)
            except Exception:
                tmp.unlink(missing_ok=True)
                raise
            self._cached_payload = payload

        return payload

    def clear(self) -> dict[str, Any]:
        with self._lock:
            self.payload_path.unlink(missing_ok=True)
            self._cached_payload = None
        return {"status": "empty", "cleared": True}

    def read_payload(self) -> dict[str, Any] | None:
        with self._lock:
            if self._cached_payload is not None:
                return self._cached_payload
            if not self.payload_path.exists():
                return None
            try:
                data = json.loads(self.payload_path.read_text(encoding="utf-8"))
                if isinstance(data, dict) and data.get("status") == "ok":
                    self._cached_payload = data
                    return data
            except Exception:
                return None
            return None

    def get_manifest(
        self,
        muse_tracks: list[dict[str, Any]] | None = None,
        local_play_counts: dict[str, int] | None = None,
        preview_limit: int = 18,
    ) -> dict[str, Any]:
        payload = self.read_payload()
        if not payload:
            return {"status": "empty"}

        entries = payload.get("entries") or []
        matched_rows: list[dict[str, Any]] = []
        matched_total = 0
        matched_unplayed = 0
        today_utc = dt.datetime.now(dt.timezone.utc).date()

        def _memory_score(entry: dict[str, Any]) -> float:
            dates = entry.get("qualifyingDates") or []
            if dates:
                total = 0.0
                for iso in dates:
                    try:
                        d = dt.date.fromisoformat(iso)
                    except ValueError:
                        continue
                    days = max(1, (today_utc - d).days)
                    total += 1.0 / (days ** 0.5)
                if total > 0:
                    return total
            try:
                last_d = dt.date.fromisoformat(str(entry.get("lastQualifyingDate") or ""))
                days = max(1, (today_utc - last_d).days)
            except ValueError:
                days = 365
            return float(entry.get("qualifyingDays") or 1) / (days ** 0.5)

        if muse_tracks:
            by_key: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
            for t in muse_tracks:
                k = (normalize_reunion_text(t.get("author")), normalize_reunion_text(t.get("title")))
                if k[0] and k[1]:
                    by_key[k].append(t)
            plays = local_play_counts or {}
            for e in entries:
                cands = by_key.get((e["normArtist"], e["normTitle"]))
                if not cands or len(cands) != 1:
                    continue
                matched_total += 1
                track = cands[0]
                if plays.get(track["id"], 0) > 0:
                    continue
                matched_unplayed += 1
                mscore = _memory_score(e)
                id_count = int(e.get("appleTrackIDCount") or 1)
                matched_rows.append(
                    {
                        "songID": track["id"],
                        "title": track.get("title") or e["displayTitle"],
                        "artist": track.get("author") or e["displayArtist"],
                        "album": track.get("album") or "",
                        "normArtist": e["normArtist"],
                        "normTitle": e["normTitle"],
                        "qualifyingDays": e["qualifyingDays"],
                        "qualifyingPlays": e["qualifyingPlays"],
                        "lastQualifyingDate": e["lastQualifyingDate"],
                        "memoryScore": round(mscore, 4),
                        "appleTrackIDCount": id_count,
                        "matchConfidence": "high" if id_count <= 1 else "multi_id",
                    }
                )

        high_conf_ready = sum(1 for c in matched_rows if c["matchConfidence"] == "high")
        matched_rows.sort(
            key=lambda c: (
                0 if c["matchConfidence"] == "high" else 1,
                -c["memoryScore"],
                -int(str(c["lastQualifyingDate"]).replace("-", "") or "0"),
                c["normArtist"],
                c["normTitle"],
            )
        )

        # Build the exact confidence-tiered 2+1 daily preview:
        # High-confidence single-ID tracks prioritized first, multi-ID kept as supplements.
        today_sample: list[dict[str, Any]] = []
        used_artists: set[str] = set()
        used_ids: set[str] = set()
        for c in matched_rows:
            if len(today_sample) >= 2:
                break
            if c["normArtist"] in used_artists:
                continue
            item = {k: v for k, v in c.items() if k not in ("normArtist", "normTitle")}
            item["slot"] = "memory_decay"
            today_sample.append(item)
            used_artists.add(c["normArtist"])
            used_ids.add(c["songID"])

        recent_sorted = sorted(
            matched_rows,
            key=lambda c: (
                0 if c["matchConfidence"] == "high" else 1,
                -int(str(c["lastQualifyingDate"]).replace("-", "") or "0"),
                -c["memoryScore"],
                c["normArtist"],
                c["normTitle"],
            ),
        )
        for c in recent_sorted:
            if len(today_sample) >= 3:
                break
            if c["songID"] in used_ids or c["normArtist"] in used_artists:
                continue
            item = {k: v for k, v in c.items() if k not in ("normArtist", "normTitle")}
            item["slot"] = "recent_cooldown"
            today_sample.append(item)
            used_artists.add(c["normArtist"])
            used_ids.add(c["songID"])

        matched_preview = [
            {k: v for k, v in c.items() if k not in ("normArtist", "normTitle")}
            for c in matched_rows[:preview_limit]
        ]

        return {
            "status": "ok",
            "schemaVersion": payload.get("schemaVersion", SCHEMA_VERSION),
            "strategy": "apple-reunion-actr-2plus1-v1",
            "snapshotID": payload.get("snapshotID"),
            "importedAt": payload.get("importedAt"),
            "sha256": payload.get("sha256"),
            "sourceFile": payload.get("sourceFile"),
            "dateRange": payload.get("dateRange"),
            "stats": payload.get("stats"),
            "entryCount": len(entries),
            "libraryPreview": {
                "matchedInLibrary": matched_total,
                "unplayedReady": matched_unplayed,
                "highConfidenceReady": high_conf_ready,
                "todaySample": today_sample,
                "topCandidates": matched_preview,
            }
            if muse_tracks
            else None,
        }
