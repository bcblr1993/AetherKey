#!/usr/bin/env python3
"""Build AetherKey's built-in offline SQLite domain lexicon.

Produces:
  - Resources/extended_lexicon.sqlite
  - Resources/ExtendedLexicon-LICENSES.txt

Domains (bitmask values matching DomainLexiconMask in Swift):
  - 1 (1<<0): China places (provinces, cities, counties/districts, townships/streets, HK/MO/TW, landmarks/hubs)
  - 2 (1<<1): Chinese idioms (30k+ idioms + curated variants + 4-char abbreviations)
  - 4 (1<<2): Classical Chinese (high-frequency literary compounds + classic prose/canon quotes)
  - 8 (1<<3): Classic poetry (Tang/Song/Yuan/Shijing/Chuci/famous verses + next-line continuations)
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
import unicodedata

ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "Resources"
OUTPUT_DB = RESOURCES / "extended_lexicon.sqlite"
OUTPUT_LICENSES = RESOURCES / "ExtendedLexicon-LICENSES.txt"
LEXICON_JSON = RESOURCES / "lexicon.json"

DOMAIN_CHINA_PLACES = 1 << 0   # 1
DOMAIN_IDIOMS       = 1 << 1   # 2
DOMAIN_CLASSICAL    = 1 << 2   # 4
DOMAIN_POETRY       = 1 << 3   # 8

CJK_RE = re.compile(r"^[\u3400-\u4dbf\u4e00-\u9fff]+$")
CLAUSE_SPLIT_RE = re.compile(r"[，。！？；：、,.!?;:\n\r\t「」『』“”‘’\"'（）()《》【】\[\]—…·•\s]+")

# ---------------------------------------------------------------------------
# 1. Curated multi-pronunciation / polyphone calibration tables
# ---------------------------------------------------------------------------

# Authoritative China place-name syllable overrides: word -> (standard_syllables, [tolerant_alt_syllables])
CHINA_PLACE_POLYPHONES: dict[str, tuple[str, list[str]]] = {
    "番禺": ("pan yu", ["fan yu"]),
    "番禺区": ("pan yu qu", ["fan yu qu"]),
    "六安": ("lu an", ["liu an"]),
    "六安市": ("lu an shi", ["liu an shi"]),
    "六合": ("lu he", ["liu he"]),
    "六合区": ("lu he qu", ["liu he qu"]),
    "亳州": ("bo zhou", []),
    "亳州市": ("bo zhou shi", []),
    "洪洞": ("hong tong", ["hong dong"]),
    "洪洞县": ("hong tong xian", ["hong dong xian"]),
    "蔚县": ("yu xian", ["wei xian"]),
    "乐清": ("yue qing", ["le qing"]),
    "乐清市": ("yue qing shi", ["le qing shi"]),
    "台州": ("tai zhou", []),
    "台州市": ("tai zhou shi", []),
    "丽水": ("li shui", []),
    "丽水市": ("li shui shi", []),
    "蚌埠": ("beng bu", ["bang bu"]),
    "蚌埠市": ("beng bu shi", ["bang bu shi"]),
    "铅山": ("yan shan", ["qian shan"]),
    "铅山县": ("yan shan xian", ["qian shan xian"]),
    "歙县": ("she xian", []),
    "大埔": ("da bu", ["da pu"]),
    "大埔县": ("da bu xian", ["da pu xian"]),
    "单县": ("shan xian", ["dan xian"]),
    "百色": ("bai se", ["bo se"]),
    "百色市": ("bai se shi", ["bo se shi"]),
    "东莞": ("dong guan", []),
    "东莞市": ("dong guan shi", []),
    "重庆": ("chong qing", []),
    "重庆市": ("chong qing shi", []),
    "厦门": ("xia men", []),
    "厦门市": ("xia men shi", []),
    "长沙": ("chang sha", []),
    "长沙市": ("chang sha shi", []),
    "长春": ("chang chun", []),
    "长春市": ("chang chun shi", []),
    "朝阳": ("chao yang", []),
    "朝阳区": ("chao yang qu", []),
    "朝阳市": ("chao yang shi", []),
    "浒墅关": ("xu shu guan", ["hu shu guan"]),
    "甪直": ("lu zhi", []),
    "甪直镇": ("lu zhi zhen", []),
    "乐亭": ("lao ting", ["le ting"]),
    "乐亭县": ("lao ting xian", ["le ting xian"]),
    "大城": ("dai cheng", ["da cheng"]),
    "大城县": ("dai cheng xian", ["da cheng xian"]),
    "繁峙": ("fan shi", ["fan zhi"]),
    "繁峙县": ("fan shi xian", ["fan zhi xian"]),
    "长子": ("zhang zi", ["chang zi"]),
    "长子县": ("zhang zi xian", ["chang zi xian"]),
    "解州": ("hai zhou", ["xie zhou", "jie zhou"]),
    "解州镇": ("hai zhou zhen", ["xie zhou zhen", "jie zhou zhen"]),
    "涡阳": ("guo yang", ["wo yang"]),
    "涡阳县": ("guo yang xian", ["wo yang xian"]),
    "枞阳": ("zong yang", ["cong yang"]),
    "枞阳县": ("zong yang xian", ["cong yang xian"]),
    "宿州": ("su zhou", []),
    "宿州市": ("su zhou shi", []),
    "宿迁": ("su qian", []),
    "宿迁市": ("su qian shi", []),
    "盱眙": ("xu yi", []),
    "盱眙县": ("xu yi xian", []),
    "荥阳": ("xing yang", ["ying yang"]),
    "荥阳市": ("xing yang shi", ["ying yang shi"]),
    "浚县": ("xun xian", ["jun xian"]),
    "泌阳": ("bi yang", ["mi yang"]),
    "泌阳县": ("bi yang xian", ["mi yang xian"]),
    "渑池": ("mian chi", []),
    "渑池县": ("mian chi xian", []),
    "莘县": ("shen xian", ["xin xian"]),
    "茌平": ("chi ping", []),
    "茌平区": ("chi ping qu", []),
    "临朐": ("lin qu", []),
    "临朐县": ("lin qu xian", []),
    "鄄城": ("juan cheng", []),
    "鄄城县": ("juan cheng xian", []),
    "费县": ("fei xian", ["bi xian"]),
    "鄠邑": ("hu yi", []),
    "鄠邑区": ("hu yi qu", []),
    "柞水": ("zha shui", ["zuo shui"]),
    "柞水县": ("zha shui xian", ["zuo shui xian"]),
    "乾县": ("qian xian", []),
    "监利": ("jian li", []),
    "监利市": ("jian li shi", []),
    "猇亭": ("xiao ting", []),
    "猇亭区": ("xiao ting qu", []),
    "耒阳": ("lei yang", []),
    "耒阳市": ("lei yang shi", []),
    "郴州": ("chen zhou", []),
    "郴州市": ("chen zhou shi", []),
    "汨罗": ("mi luo", []),
    "汨罗市": ("mi luo shi", []),
    "鄱阳": ("po yang", []),
    "鄱阳县": ("po yang xian", []),
    "婺源": ("wu yuan", []),
    "婺源县": ("wu yuan xian", []),
    "建瓯": ("jian ou", []),
    "建瓯市": ("jian ou shi", []),
    "长汀": ("chang ting", []),
    "长汀县": ("chang ting xian", []),
    "儋州": ("dan zhou", []),
    "儋州市": ("dan zhou shi", []),
    "珲春": ("hun chun", ["hui chun"]),
    "珲春市": ("hun chun shi", ["hui chun shi"]),
    "藁城": ("gao cheng", []),
    "藁城区": ("gao cheng qu", []),
    "井陉": ("jing xing", []),
    "井陉县": ("jing xing xian", []),
    "犍为": ("qian wei", ["jian wei"]),
    "犍为县": ("qian wei xian", ["jian wei xian"]),
    "涪陵": ("fu ling", []),
    "涪陵区": ("fu ling qu", []),
    "什邡": ("shi fang", []),
    "什邡市": ("shi fang shi", []),
    "郫都": ("pi du", []),
    "郫都区": ("pi du qu", []),
    "邛崃": ("qiong lai", []),
    "邛崃市": ("qiong lai shi", []),
    "阆中": ("lang zhong", []),
    "阆中市": ("lang zhong shi", []),
    "都匀": ("du yun", []),
    "都匀市": ("du yun shi", []),
    "宕昌": ("tan chang", ["dang chang"]),
    "宕昌县": ("tan chang xian", ["dang chang xian"]),
    "喀什": ("ka shi", []),
    "喀什市": ("ka shi shi", []),
    "喀什地区": ("ka shi di qu", []),
    "吐鲁番": ("tu lu fan", []),
    "阿坝": ("a ba", []),
    "康定": ("kang ding", []),
    "康定市": ("kang ding shi", []),
    "安吉": ("an ji", []),
    "安吉县": ("an ji xian", []),
    "西塘": ("xi tang", []),
    "西塘镇": ("xi tang zhen", []),
    "泸沽": ("lu gu", []),
    "泸沽湖": ("lu gu hu", []),
    "芒市": ("mang shi", []),
    "景洪": ("jing hong", []),
    "景洪市": ("jing hong shi", []),
    "曲阜": ("qu fu", []),
    "曲阜市": ("qu fu shi", []),
    "曲靖": ("qu jing", []),
    "曲靖市": ("qu jing shi", []),
    "红寺堡": ("hong si bu", ["hong si bao"]),
    "红寺堡区": ("hong si bu qu", ["hong si bao qu"]),
    "柴桑": ("chai sang", []),
    "石柱": ("shi zhu", []),
    "齐齐哈尔": ("qi qi ha er", []),
    "呼和浩特": ("hu he hao te", []),
    "乌鲁木齐": ("wu lu mu qi", []),
    "西双版纳": ("xi shuang ban na", []),
    "香格里拉": ("xiang ge li la", []),
    "香格里拉市": ("xiang ge li la shi", []),
    "日喀则": ("ri ka ze", []),
    "日喀则市": ("ri ka ze shi", []),
    "那曲": ("na qu", []),
    "那曲市": ("na qu shi", []),
    "昌都": ("chang du", []),
    "昌都市": ("chang du shi", []),
    "林芝": ("lin zhi", []),
    "林芝市": ("lin zhi shi", []),
    "山南": ("shan nan", []),
    "山南市": ("shan nan shi", []),
    "拉萨": ("la sa", []),
    "拉萨市": ("la sa shi", []),
    "库尔勒": ("ku er le", []),
    "库尔勒市": ("ku er le shi", []),
    "阿克苏": ("a ke su", []),
    "阿勒泰": ("a le tai", []),
    "格尔木": ("ge er mu", []),
    "满洲里": ("man zhou li", []),
    "鄂尔多斯": ("e er duo si", []),
    "呼伦贝尔": ("hu lun bei er", []),
    "锡林浩特": ("xi lin hao te", []),
    "巴彦淖尔": ("ba yan nao er", []),
    "乌兰察布": ("wu lan cha bu", []),
    "克拉玛依": ("ke la ma yi", []),
    "图木舒克": ("tu mu shu ke", []),
    "可克达拉": ("ke ke da la", []),
    "霍林郭勒": ("huo lin guo le", []),
    "马尔康": ("ma er kang", []),
    "若尔盖": ("ruo er gai", []),
    "嘉峪关": ("jia yu guan", []),
    "三沙": ("san sha", []),
    "三沙市": ("san sha shi", []),
    "雄安": ("xiong an", []),
    "雄安新区": ("xiong an xin qu", []),
}

# Curated China landmarks, 5A scenic spots, commercial hubs, mountains, rivers, lakes, transport hubs
CURATED_CHINA_LANDMARKS: list[str] = [
    # 京津冀
    "天安门", "天安门广场", "故宫", "故宫博物院", "颐和园", "圆明园", "八达岭", "八达岭长城",
    "慕田峪长城", "天坛", "北海公园", "什刹海", "后海", "南锣鼓巷", "王府井", "三里屯",
    "国贸", "中关村", "五道口", "西二旗", "望京", "亦庄", "回龙观", "天通苑", "上地", "西单",
    "金融街", "丽泽商务区", "北京南站", "北京西站", "北京站", "北京朝阳站", "首都国际机场",
    "大兴国际机场", "环球影城", "古北水镇", "承德避暑山庄", "北戴河", "山海关", "白洋淀",
    "野三坡", "崇礼", "正定古城", "五大道", "滨海新区", "天津之眼", "意式风情区",
    # 长三角
    "陆家嘴", "外滩", "南京路", "淮海路", "静安寺", "徐家汇", "新天地", "田子坊", "张江",
    "漕河泾", "五角场", "虹桥枢纽", "上海虹桥", "上海虹桥站", "上海南站", "上海站",
    "浦东国际机场", "上海迪士尼", "朱家角", "崇明岛", "浦东新区", "临港新片区",
    "西湖", "西溪湿地", "灵隐寺", "雷峰塔", "千岛湖", "未来科技城", "滨江高新区", "钱江新城",
    "武林广场", "杭州东站", "杭州西站", "萧山机场", "乌镇", "西塘", "南浔", "南浔古镇",
    "普陀山", "雁荡山", "莫干山", "横店", "横店影视城", "神仙居", "天台山", "东极岛", "舟山群岛",
    "夫子庙", "秦淮河", "玄武湖", "紫金山", "中山陵", "新街口", "河西新城", "南京南站",
    "拙政园", "狮子林", "寒山寺", "虎丘", "金鸡湖", "苏州工业园区", "周庄", "同里", "平江路",
    "太湖", "鼋头渚", "灵山大佛", "瘦西湖", "花果山", "云龙湖", "恐龙园", "天目湖",
    "黄山", "九华山", "天柱山", "宏村", "西递", "呈坎", "屯溪老街", "巢湖", "三河古镇",
    # 粤港澳大湾区 & 华南
    "广州塔", "珠江新城", "天河城", "北京路", "上下九", "沙面", "白云山", "长隆", "广州南站",
    "白云国际机场", "南沙自贸区", "琶洲", "科学城", "大学城", "南山科技园", "后海", "前海",
    "蛇口", "车公庙", "华强北", "福田中心区", "深圳湾", "大小梅沙", "大鹏半岛", "深圳北站",
    "宝安国际机场", "松山湖", "横琴", "横琴粤澳深度合作区", "情侣路", "日月贝", "丹霞山",
    "开平碉楼", "罗浮山", "鼎湖山", "南澳岛", "巽寮湾", "双月湾",
    "维多利亚港", "太平山顶", "铜锣湾", "尖沙咀", "旺角", "中环", "油麻地", "兰桂坊",
    "大屿山", "赤鱲角", "大三巴", "大三巴牌坊", "路氹城", "威尼斯人", "官也街",
    "日月潭", "阿里山", "太鲁阁", "垦丁", "九份", "淡水", "西门町", "台北故宫", "澎湖列岛",
    "桂林山水", "漓江", "阳朔", "遇龙河", "象鼻山", "龙脊梯田", "涠洲岛", "德天瀑布", "青秀山",
    "亚龙湾", "海棠湾", "大东海", "天涯海角", "蜈支洲岛", "分界洲岛", "南山寺", "五指山", "博鳌",
    "鼓浪屿", "曾厝垵", "中山路", "武夷山", "福建土楼", "南靖土楼", "永定土楼", "三坊七巷",
    "平潭岛", "湄洲岛", "清源山", "太姥山", "霞浦滩涂",
    # 西南
    "宽窄巷子", "锦里", "春熙路", "太古里", "天府广场", "天府新区", "高新南区", "武侯祠",
    "杜甫草堂", "大熊猫繁育研究基地", "都江堰", "青城山", "三星堆", "乐山大佛", "峨眉山",
    "九寨沟", "黄龙", "四姑娘山", "稻城亚丁", "稻城", "色达", "新都桥", "海螺沟", "剑门关",
    "蜀南竹海", "阆中古城", "光雾山", "成都东站", "天府国际机场", "双流国际机场",
    "洪崖洞", "解放碑", "朝天门", "磁器口", "李子坝", "南山一棵树", "大足石刻", "武隆天坑",
    "仙女山", "白帝城", "巫山小三峡", "长江三峡", "重庆北站", "重庆西站", "江北国际机场",
    "大理古城", "洱海", "苍山", "双廊", "喜洲", "丽江古城", "束河古镇", "玉龙雪山", "蓝月谷",
    "泸沽湖", "虎跳峡", "普达措", "梅里雪山", "独克宗古城", "滇池", "石林", "抚仙湖", "元阳梯田",
    "普者黑", "西双版纳", "告庄西双景", "腾冲热海", "和顺古镇", "瑞丽口岸", "无量山", "高黎贡山",
    "黄果树瀑布", "荔波小七孔", "西江千户苗寨", "镇远古镇", "梵净山", "青岩古镇", "织金洞",
    "赤水丹霞", "万峰林", "遵义会议会址",
    "布达拉宫", "大昭寺", "八廓街", "纳木错", "羊卓雍错", "玛旁雍错", "珠穆朗玛峰", "珠峰大本营",
    "雅鲁藏布大峡谷", "南迦巴瓦峰", "巴松措", "然乌湖", "扎什伦布寺", "冈仁波齐", "古格王朝",
    # 西北
    "兵马俑", "秦始皇陵", "大雁塔", "大唐不夜城", "大唐芙蓉园", "回民街", "钟鼓楼", "西安城墙",
    "华清宫", "华山", "太白山", "壶口瀑布", "法门寺", "终南山", "曲江新区", "高新区", "西安北站",
    "咸阳国际机场", "莫高窟", "鸣沙山", "月牙泉", "雅丹魔鬼城", "七彩丹霞", "嘉峪关关城",
    "麦积山石窟", "扎尕那", "拉卜楞寺", "崆峒山", "青海湖", "茶卡盐湖", "翡翠湖", "塔尔寺",
    "可可西里", "三江源", "沙坡头", "镇北堡西部影城", "西夏王陵", "贺兰山", "六盘山",
    "天山天池", "喀纳斯", "禾木", "赛里木湖", "那拉提", "巴音布鲁克", "独库公路", "伊昭公路",
    "喀什古城", "帕米尔高原", "慕士塔格峰", "火焰山", "葡萄沟", "博斯腾湖", "罗布泊", "塔克拉玛干",
    "可可托海", "魔鬼城", "国际大巴扎",
    # 华中 & 华东内陆
    "黄鹤楼", "东湖", "户部巷", "光谷", "江汉路", "武汉大学", "武汉站", "汉口站", "天河国际机场",
    "武当山", "神农架", "恩施大峡谷", "三峡大坝", "古隆中", "赤壁古战场", "清江画廊",
    "橘子洲", "岳麓山", "岳麓书院", "五一广场", "梅溪湖", "长沙南站", "张家界", "武陵源", "天门山",
    "凤凰古城", "芙蓉镇", "衡山", "南岳衡山", "岳阳楼", "洞庭湖", "韶山", "东江湖", "崀山",
    "庐山", "三清山", "龙虎山", "井冈山", "滕王阁", "鄱阳湖", "明月山", "武功山", "望仙谷",
    "景德镇", "陶溪川", "瑶里古镇", "篁岭",
    "少林寺", "嵩山", "龙门石窟", "白马寺", "老君山", "云台山", "清明上河园", "殷墟", "红旗渠",
    "尧山", "鸡公山", "郑东新区", "郑州东站", "新郑国际机场",
    "泰山", "趵突泉", "大明湖", "千佛山", "崂山", "栈桥", "八大关", "五四广场", "金沙滩",
    "蓬莱阁", "长岛", "刘公岛", "台儿庄古城", "三孔", "微山湖", "青州古城",
    "平遥古城", "云冈石窟", "五台山", "悬空寺", "恒山", "乔家大院", "王家大院", "皇城相府",
    "晋祠", "雁门关", "绵山", "太行山大峡谷", "壶关太行山",
    # 东北 & 内蒙
    "呼伦贝尔大草原", "额尔古纳湿地", "满洲里套娃广场", "阿尔山", "锡林郭勒草原", "响沙湾",
    "成吉思汗陵", "乌兰布统", "额济纳胡杨林", "腾格里沙漠", "巴丹吉林沙漠", "辉腾锡勒",
    "冰雪大世界", "中央大街", "圣索菲亚教堂", "太阳岛", "雪乡", "亚布力", "五大连池", "镜泊湖",
    "扎龙湿地", "北极村", "长白山", "长白山天池", "净月潭", "伪满皇宫", "查干湖", "雾凇岛",
    "沈阳故宫", "张氏帅府", "星海广场", "老虎滩", "金石滩", "棒棰岛", "红海滩", "本溪水洞",
    "千山", "鸭绿江断桥", "兴城古城", "笔架山",
    # 区域经济带与常用地理简称
    "长三角", "珠三角", "京津冀", "粤港澳大湾区", "大湾区", "江浙沪", "北上广", "北上广深",
    "成渝地区", "河西走廊", "关中平原", "华北平原", "东北平原", "长江中下游平原", "青藏高原",
    "云贵高原", "黄土高原", "内蒙古高原", "四川盆地", "塔里木盆地", "准噶尔盆地", "柴达木盆地",
    "长江", "黄河", "珠江", "淮河", "松花江", "黑龙江", "辽河", "海河", "雅鲁藏布江", "澜沧江",
    "怒江", "金沙江", "岷江", "嘉陵江", "汉江", "湘江", "赣江", "闽江", "钱塘江", "京杭大运河",
    "渤海", "黄海", "东海", "南海", "台湾海峡", "琼州海峡", "渤海湾", "杭州湾", "北部湾",
    "喜马拉雅山", "昆仑山", "天山", "祁连山", "秦岭", "太行山", "大兴安岭", "小兴安岭", "横断山脉",
    "武夷山脉", "南岭", "阴山", "贺兰山脉", "大别山", "燕山", "五岳", "东岳泰山", "西岳华山",
    "南岳衡山", "北岳恒山", "中岳嵩山",
]

# Curated high-frequency classical Chinese vocabulary & expressions (tier 1)
CURATED_CLASSICAL_VOCAB: list[tuple[str, str | None]] = [
    ("是以", "shi yi"), ("故而", "gu er"), ("然则", "ran ze"), ("抑或", "yi huo"),
    ("若之何", "ruo zhi he"), ("奈之何", "nai zhi he"), ("甚矣", "shen yi"), ("已焉", "yi yan"),
    ("此诚", "ci cheng"), ("未尝", "wei chang"), ("诚然", "cheng ran"), ("实乃", "shi nai"),
    ("实则", "shi ze"), ("盖因", "gai yin"), ("不亦", "bu yi"), ("岂非", "qi fei"),
    ("何尝", "he chang"), ("何以", "he yi"), ("何如", "he ru"), ("何其", "he qi"),
    ("何谓", "he wei"), ("何妨", "he fang"), ("何须", "he xu"), ("何止", "he zhi"),
    ("岂不", "qi bu"), ("岂敢", "qi gan"), ("岂料", "qi liao"), ("岂能", "qi neng"),
    ("岂容", "qi rong"), ("岂有", "qi you"), ("岂止", "qi zhi"), ("莫非", "mo fei"),
    ("莫若", "mo ruo"), ("莫如", "mo ru"), ("莫不", "mo bu"), ("无乃", "wu nai"),
    ("无怪乎", "wu guai hu"), ("毋庸", "wu yong"), ("毋宁", "wu ning"), ("孰若", "shu ruo"),
    ("孰能", "shu neng"), ("孰知", "shu zhi"), ("安能", "an neng"), ("安得", "an de"),
    ("安知", "an zhi"), ("焉能", "yan neng"), ("焉得", "yan de"), ("焉知", "yan zhi"),
    ("胡不", "hu bu"), ("奚为", "xi wei"), ("曷不", "he bu"), ("盍不", "he bu"),
    ("夫子", "fu zi"), ("余曰", "yu yue"), ("子曰", "zi yue"), ("诗云", "shi yun"),
    ("故曰", "gu yue"), ("或曰", "huo yue"), ("史称", "shi cheng"), ("吾辈", "wu bei"),
    ("吾侪", "wu chai"), ("尔曹", "er cao"), ("斯人", "si ren"), ("彼时", "bi shi"),
    ("尔时", "er shi"), ("尔来", "er lai"), ("向来", "xiang lai"), ("素来", "su lai"),
    ("俄而", "e er"), ("须臾", "xu yu"), ("顷刻", "qing ke"), ("旋即", "xuan ji"),
    ("既而", "ji er"), ("已而", "yi er"), ("未几", "wei ji"), ("无何", "wu he"),
    ("良久", "liang jiu"), ("久之", "jiu zhi"), ("终日", "zhong ri"), ("竟日", "jing ri"),
    ("翌日", "yi ri"), ("翌年", "yi nian"), ("越日", "yue ri"), ("诘朝", "jie zhao"),
    ("昧爽", "mei shuang"), ("平明", "ping ming"), ("薄暮", "bo mu"), ("日暮", "ri mu"),
    ("向晚", "xiang wan"), ("宵分", "xiao fen"), ("中宵", "zhong xiao"), ("平旦", "ping dan"),
    ("窃以为", "qie yi wei"), ("愚以为", "yu yi wei"), ("窃谓", "qie wei"), ("窃念", "qie nian"),
    ("兹有", "zi you"), ("兹定于", "zi ding yu"), ("谨启", "jin qi"), ("敬启", "jing qi"),
    ("谨上", "jin shang"), ("谨致", "jin zhi"), ("谨此", "jin ci"), ("肃此", "su ci"),
    ("伏惟", "fu wei"), ("尚飨", "shang xiang"), ("顿首", "dun shou"), ("拜上", "bai shang"),
    ("如晤", "ru wu"), ("见字如面", "jian zi ru mian"), ("台鉴", "tai jian"), ("钧安", "jun an"),
    ("大安", "da an"), ("康健", "kang jian"), ("顺颂", "shun song"), ("惠存", "hui cun"),
    ("雅正", "ya zheng"), ("斧正", "fu zheng"), ("赐教", "ci jiao"), ("不吝赐教", "bu lin ci jiao"),
    ("聊表寸心", "liao biao cun xin"), ("承蒙", "cheng meng"), ("敢问", "gan wen"), ("叨扰", "tao rao"),
    ("久违", "jiu wei"), ("别来无恙", "bie lai wu yang"), ("久仰", "jiu yang"), ("幸会", "xing hui"),
    ("海涵", "hai han"), ("见谅", "jian liang"), ("万望", "wan wang"), ("切盼", "qie pan"),
    ("非也", "fei ye"), ("诚如所言", "cheng ru suo yan"), ("由此观之", "you ci guan zhi"),
    ("呜呼哀哉", "wu hu ai zai"), ("微斯人", "wei si ren"), ("之乎者也", "zhi hu zhe ye"),
    ("所以者", "suo yi zhe"), ("虽则", "sui ze"), ("虽若", "sui ruo"), ("纵然", "zong ran"),
    ("纵使", "zong shi"), ("苟能", "gou neng"), ("苟非", "gou fei"), ("倘若", "tang ruo"),
    ("如若", "ru ruo"), ("假使", "jia shi"), ("假令", "jia ling"), ("向使", "xiang shi"),
    ("诚使", "cheng shi"), ("诚能", "cheng neng"), ("既已", "ji yi"), ("既而", "ji er"),
    ("尚且", "shang qie"), ("况且", "kuang qie"), ("矧乎", "shen hu"), ("况乎", "kuang hu"),
    ("非独", "fei du"), ("非徒", "fei tu"), ("非特", "fei te"), ("匪独", "fei du"),
    ("岂独", "qi du"), ("岂徒", "qi tu"), ("岂特", "qi te"), ("诚恐", "cheng kong"),
    ("深恐", "shen kong"), ("诚愿", "cheng yuan"), ("窃喜", "qie xi"), ("窃叹", "qie tan"),
    ("诚可叹", "cheng ke tan"), ("良可叹", "liang ke tan"), ("深可痛", "shen ke tong"),
    ("孟春", "meng chun"), ("仲春", "zhong chun"), ("季春", "ji chun"),
    ("孟夏", "meng xia"), ("仲夏", "zhong xia"), ("季夏", "ji xia"),
    ("孟秋", "meng qiu"), ("仲秋", "zhong qiu"), ("季秋", "ji qiu"),
    ("孟冬", "meng dong"), ("仲冬", "zhong dong"), ("季冬", "ji dong"),
    ("岁寒", "sui han"), ("岁末", "sui mo"), ("岁首", "sui shou"), ("今朝", "jin zhao"),
    ("往昔", "wang xi"), ("夙昔", "su xi"), ("古往今来", "gu wang jin lai"),
    # 经典名篇篇名
    ("论语", "lun yu"), ("道德经", "dao de jing"), ("庄子", "zhuang zi"), ("孟子", "meng zi"),
    ("左传", "zuo zhuan"), ("战国策", "zhan guo ce"), ("史记", "shi ji"), ("汉书", "han shu"),
    ("资治通鉴", "zi zhi tong jian"), ("世说新语", "shi shuo xin yu"), ("古文观止", "gu wen guan zhi"),
    ("出师表", "chu shi biao"), ("陈情表", "chen qing biao"), ("滕王阁序", "teng wang ge xu"),
    ("岳阳楼记", "yue yang lou ji"), ("醉翁亭记", "zui weng ting ji"), ("桃花源记", "tao hua yuan ji"),
    ("兰亭集序", "lan ting ji xu"), ("赤壁赋", "chi bi fu"), ("前赤壁赋", "qian chi bi fu"),
    ("后赤壁赋", "hou chi bi fu"), ("师说", "shi shuo"), ("捕蛇者说", "bu she zhe shuo"),
    ("爱莲说", "ai lian shuo"), ("陋室铭", "lou shi ming"), ("马说", "ma shuo"),
    ("小石潭记", "xiao shi tan ji"), ("阿房宫赋", "e pang gong fu"), ("六国论", "liu guo lun"),
    ("过秦论", "guo qin lun"), ("游褒禅山记", "you bao chan shan ji"), ("项脊轩志", "xiang ji xuan zhi"),
    ("核舟记", "he zhou ji"), ("送东阳马生序", "song dong yang ma sheng xu"), ("曹刿论战", "cao gui lun zhan"),
    ("邹忌讽齐王纳谏", "zou ji feng qi wang na jian"), ("生于忧患死于安乐", "sheng yu you huan si yu an le"),
    ("鱼我所欲也", "yu wo suo yu ye"), ("逍遥游", "xiao yao you"), ("劝学", "quan xue"),
    ("廉颇蔺相如列传", "lian po lin xiang ru lie zhuan"), ("鸿门宴", "hong men yan"),
    ("报任安书", "bao ren an shu"), ("归去来兮辞", "gui qu lai xi ci"), ("五柳先生传", "wu liu xian sheng zhuan"),
    ("与朱元思书", "yu zhu yuan si shu"), ("答谢中书书", "da xie zhong shu shu"), ("三峡", "san xia"),
    ("记承天寺夜游", "ji cheng tian si ye you"), ("湖心亭看雪", "hu xin ting kan xue"),
]

# Curated famous classical & poetry quotes with guaranteed standard + ancient/modern alternate readings
# Format: (word, domain, primary_syllables, [alt_syllables])
CURATED_CLASSIC_QUOTES: list[tuple[str, int, str, list[str]]] = [
    # Classical quotes (DOMAIN_CLASSICAL)
    ("学而时习之", DOMAIN_CLASSICAL, "xue er shi xi zhi", []),
    ("不亦说乎", DOMAIN_CLASSICAL, "bu yi yue hu", ["bu yi shuo hu"]),
    ("有朋自远方来", DOMAIN_CLASSICAL, "you peng zi yuan fang lai", []),
    ("不亦乐乎", DOMAIN_CLASSICAL, "bu yi le hu", []),
    ("三人行必有我师焉", DOMAIN_CLASSICAL, "san ren xing bi you wo shi yan", []),
    ("必有我师焉", DOMAIN_CLASSICAL, "bi you wo shi yan", []),
    ("己所不欲勿施于人", DOMAIN_CLASSICAL, "ji suo bu yu wu shi yu ren", []),
    ("己所不欲", DOMAIN_CLASSICAL, "ji suo bu yu", []),
    ("勿施于人", DOMAIN_CLASSICAL, "wu shi yu ren", []),
    ("逝者如斯夫", DOMAIN_CLASSICAL, "shi zhe ru si fu", []),
    ("不舍昼夜", DOMAIN_CLASSICAL, "bu she zhou ye", []),
    ("道可道非常道", DOMAIN_CLASSICAL, "dao ke dao fei chang dao", []),
    ("非常道", DOMAIN_CLASSICAL, "fei chang dao", []),
    ("名可名非常名", DOMAIN_CLASSICAL, "ming ke ming fei chang ming", []),
    ("上善若水", DOMAIN_CLASSICAL, "shang shan ruo shui", []),
    ("厚德载物", DOMAIN_CLASSICAL, "hou de zai wu", []),
    ("自强不息", DOMAIN_CLASSICAL, "zi qiang bu xi", []),
    ("天行健君子以自强不息", DOMAIN_CLASSICAL, "tian xing jian jun zi yi zi qiang bu xi", []),
    ("地势坤君子以厚德载物", DOMAIN_CLASSICAL, "di shi kun jun zi yi hou de zai wu", []),
    ("先天下之忧而忧", DOMAIN_CLASSICAL, "xian tian xia zhi you er you", []),
    ("后天下之乐而乐", DOMAIN_CLASSICAL, "hou tian xia zhi le er le", []),
    ("不以物喜不以己悲", DOMAIN_CLASSICAL, "bu yi wu xi bu yi ji bei", []),
    ("落霞与孤鹜齐飞", DOMAIN_CLASSICAL, "luo xia yu gu wu qi fei", []),
    ("秋水共长天一色", DOMAIN_CLASSICAL, "qiu shui gong chang tian yi se", []),
    ("物华天宝", DOMAIN_CLASSICAL, "wu hua tian bao", []),
    ("人杰地灵", DOMAIN_CLASSICAL, "ren jie di ling", []),
    ("浩浩汤汤", DOMAIN_CLASSICAL, "hao hao shang shang", ["hao hao tang tang"]),
    ("横无际涯", DOMAIN_CLASSICAL, "heng wu ji ya", []),
    ("朝晖夕阴", DOMAIN_CLASSICAL, "zhao hui xi yin", []),
    ("气象万千", DOMAIN_CLASSICAL, "qi xiang wan qian", []),
    ("醉翁之意不在酒", DOMAIN_CLASSICAL, "zui weng zhi yi bu zai jiu", []),
    ("在乎山水之间也", DOMAIN_CLASSICAL, "zai hu shan shui zhi jian ye", []),
    ("出淤泥而不染", DOMAIN_CLASSICAL, "chu yu ni er bu ran", []),
    ("濯清涟而不妖", DOMAIN_CLASSICAL, "zhuo qing lian er bu yao", []),
    ("山不在高有仙则名", DOMAIN_CLASSICAL, "shan bu zai gao you xian ze ming", []),
    ("水不在深有龙则灵", DOMAIN_CLASSICAL, "shui bu zai shen you long ze ling", []),
    ("斯是陋室惟吾德馨", DOMAIN_CLASSICAL, "si shi lou shi wei wu de xin", []),
    ("苔痕上阶绿", DOMAIN_CLASSICAL, "tai hen shang jie lv", ["tai hen shang jie lu"]),
    ("草色入帘青", DOMAIN_CLASSICAL, "cao se ru lian qing", []),
    ("谈笑有鸿儒", DOMAIN_CLASSICAL, "tan xiao you hong ru", []),
    ("往来无白丁", DOMAIN_CLASSICAL, "wang lai wu bai ding", []),
    ("业精于勤荒于嬉", DOMAIN_CLASSICAL, "ye jing yu qin huang yu xi", []),
    ("行成于思毁于随", DOMAIN_CLASSICAL, "xing cheng yu si hui yu sui", []),
    ("师者所以传道受业解惑也", DOMAIN_CLASSICAL, "shi zhe suo yi chuan dao shou ye jie huo ye", []),
    ("青取之于蓝而青于蓝", DOMAIN_CLASSICAL, "qing qu zhi yu lan er qing yu lan", []),
    ("不积跬步无以至千里", DOMAIN_CLASSICAL, "bu ji kui bu wu yi zhi qian li", []),
    ("不积小流无以成江海", DOMAIN_CLASSICAL, "bu ji xiao liu wu yi cheng jiang hai", []),
    ("锲而不舍金石可镂", DOMAIN_CLASSICAL, "qie er bu she jin shi ke lou", []),
    ("生于忧患死于安乐", DOMAIN_CLASSICAL, "sheng yu you huan si yu an le", []),
    ("富贵不能淫", DOMAIN_CLASSICAL, "fu gui bu neng yin", []),
    ("贫贱不能移", DOMAIN_CLASSICAL, "pin jian bu neng yi", []),
    ("威武不能屈", DOMAIN_CLASSICAL, "wei wu bu neng qu", []),
    ("得道者多助", DOMAIN_CLASSICAL, "de dao zhe duo zhu", []),
    ("失道者寡助", DOMAIN_CLASSICAL, "shi dao zhe gua zhu", []),
    ("天将降大任于是人也", DOMAIN_CLASSICAL, "tian jiang jiang da ren yu shi ren ye", []),
    ("鞠躬尽瘁死而后已", DOMAIN_CLASSICAL, "ju gong jin cui si er hou yi", []),
    ("受任于败军之际", DOMAIN_CLASSICAL, "shou ren yu bai jun zhi ji", []),
    ("奉命于危难之间", DOMAIN_CLASSICAL, "feng ming yu wei nan zhi jian", []),
    ("亲贤臣远小人", DOMAIN_CLASSICAL, "qin xian chen yuan xiao ren", []),
    ("非淡泊无以明志", DOMAIN_CLASSICAL, "fei dan bo wu yi ming zhi", []),
    ("非宁静无以致远", DOMAIN_CLASSICAL, "fei ning jing wu yi zhi yuan", []),
    ("水能载舟亦能覆舟", DOMAIN_CLASSICAL, "shui neng zai zhou yi neng fu zhou", []),
    ("千里之行始于足下", DOMAIN_CLASSICAL, "qian li zhi xing shi yu zu xia", []),
    ("合抱之木生于毫末", DOMAIN_CLASSICAL, "he bao zhi mu sheng yu hao mo", []),
    ("九层之台起于累土", DOMAIN_CLASSICAL, "jiu ceng zhi tai qi yu lei tu", []),
    ("知人者智自知者明", DOMAIN_CLASSICAL, "zhi ren zhe zhi zi zhi zhe ming", []),
    ("胜人者有力自胜者强", DOMAIN_CLASSICAL, "sheng ren zhe you li zi sheng zhe qiang", []),
    ("人固有一死", DOMAIN_CLASSICAL, "ren gu you yi si", []),
    ("或重于泰山或轻于鸿毛", DOMAIN_CLASSICAL, "huo zhong yu tai shan huo qing yu hong mao", []),
    ("寄蜉蝣于天地", DOMAIN_CLASSICAL, "ji fu you yu tian di", []),
    ("渺沧海之一粟", DOMAIN_CLASSICAL, "miao cang hai zhi yi su", []),
    ("清风徐来水波不兴", DOMAIN_CLASSICAL, "qing feng xu lai shui bo bu xing", []),
    ("惟江上之清风", DOMAIN_CLASSICAL, "wei jiang shang zhi qing feng", []),
    ("与山间之明月", DOMAIN_CLASSICAL, "yu shan jian zhi ming yue", []),
    ("群贤毕至", DOMAIN_CLASSICAL, "qun xian bi zhi", []),
    ("少长咸集", DOMAIN_CLASSICAL, "shao zhang xian ji", ["shao chang xian ji"]),
    ("茂林修竹", DOMAIN_CLASSICAL, "mao lin xiu zhu", []),
    ("流觞曲水", DOMAIN_CLASSICAL, "liu shang qu shui", []),
    ("惠风和畅", DOMAIN_CLASSICAL, "hui feng he chang", []),
    ("天朗气清", DOMAIN_CLASSICAL, "tian lang qi qing", []),
    ("仰观宇宙之大", DOMAIN_CLASSICAL, "yang guan yu zhou zhi da", []),
    ("俯察品类之盛", DOMAIN_CLASSICAL, "fu cha pin lei zhi sheng", []),
    ("阿房宫赋", DOMAIN_CLASSICAL, "e pang gong fu", ["a fang gong fu"]),
    ("知否知否", DOMAIN_POETRY, "zhi fou zhi fou", []),
    # Poetry titles & famous verses with ancient/modern dual keys (DOMAIN_POETRY)
    ("将进酒", DOMAIN_POETRY, "qiang jin jiu", ["jiang jin jiu"]),
    ("春江花月夜", DOMAIN_POETRY, "chun jiang hua yue ye", []),
    ("蜀道难", DOMAIN_POETRY, "shu dao nan", []),
    ("行路难", DOMAIN_POETRY, "xing lu nan", []),
    ("琵琶行", DOMAIN_POETRY, "pi pa xing", ["pi pa hang"]),
    ("长恨歌", DOMAIN_POETRY, "chang hen ge", []),
    ("静夜思", DOMAIN_POETRY, "jing ye si", []),
    ("春望", DOMAIN_POETRY, "chun wang", []),
    ("登高", DOMAIN_POETRY, "deng gao", []),
    ("水调歌头", DOMAIN_POETRY, "shui diao ge tou", []),
    ("念奴娇", DOMAIN_POETRY, "nian nu jiao", []),
    ("满江红", DOMAIN_POETRY, "man jiang hong", []),
    ("青玉案", DOMAIN_POETRY, "qing yu an", []),
    ("声声慢", DOMAIN_POETRY, "sheng sheng man", []),
    ("如梦令", DOMAIN_POETRY, "ru meng ling", []),
    ("江城子", DOMAIN_POETRY, "jiang cheng zi", []),
    ("定风波", DOMAIN_POETRY, "ding feng bo", []),
    ("临江仙", DOMAIN_POETRY, "lin jiang xian", []),
    ("沁园春", DOMAIN_POETRY, "qin yuan chun", []),
    ("破阵子", DOMAIN_POETRY, "po zhen zi", []),
    ("永遇乐", DOMAIN_POETRY, "yong yu le", []),
    ("虞美人", DOMAIN_POETRY, "yu mei ren", []),
    ("雨霖铃", DOMAIN_POETRY, "yu lin ling", []),
    ("蝶恋花", DOMAIN_POETRY, "die lian hua", []),
    ("鹊桥仙", DOMAIN_POETRY, "que qiao xian", []),
    ("钗头凤", DOMAIN_POETRY, "chai tou feng", []),
    ("天净沙", DOMAIN_POETRY, "tian jing sha", []),
    ("床前明月光", DOMAIN_POETRY, "chuang qian ming yue guang", []),
    ("疑是地上霜", DOMAIN_POETRY, "yi shi di shang shuang", []),
    ("举头望明月", DOMAIN_POETRY, "ju tou wang ming yue", []),
    ("低头思故乡", DOMAIN_POETRY, "di tou si gu xiang", []),
    ("春眠不觉晓", DOMAIN_POETRY, "chun mian bu jue xiao", []),
    ("处处闻啼鸟", DOMAIN_POETRY, "chu chu wen ti niao", []),
    ("夜来风雨声", DOMAIN_POETRY, "ye lai feng yu sheng", []),
    ("花落知多少", DOMAIN_POETRY, "hua luo zhi duo shao", []),
    ("白日依山尽", DOMAIN_POETRY, "bai ri yi shan jin", []),
    ("黄河入海流", DOMAIN_POETRY, "huang he ru hai liu", []),
    ("欲穷千里目", DOMAIN_POETRY, "yu qiong qian li mu", []),
    ("更上一层楼", DOMAIN_POETRY, "geng shang yi ceng lou", []),
    ("天生我材必有用", DOMAIN_POETRY, "tian sheng wo cai bi you yong", []),
    ("千金散尽还复来", DOMAIN_POETRY, "qian jin san jin huan fu lai", ["qian jin san jin hai fu lai"]),
    ("长风破浪会有时", DOMAIN_POETRY, "chang feng po lang hui you shi", []),
    ("直挂云帆济沧海", DOMAIN_POETRY, "zhi gua yun fan ji cang hai", []),
    ("明月几时有", DOMAIN_POETRY, "ming yue ji shi you", []),
    ("把酒问青天", DOMAIN_POETRY, "ba jiu wen qing tian", []),
    ("但愿人长久", DOMAIN_POETRY, "dan yuan ren chang jiu", []),
    ("千里共婵娟", DOMAIN_POETRY, "qian li gong chan juan", []),
    ("人有悲欢离合", DOMAIN_POETRY, "ren you bei huan li he", []),
    ("月有阴晴圆缺", DOMAIN_POETRY, "yue you yin qing yuan que", []),
    ("海上生明月", DOMAIN_POETRY, "hai shang sheng ming yue", []),
    ("天涯共此时", DOMAIN_POETRY, "tian ya gong ci shi", []),
    ("山重水复疑无路", DOMAIN_POETRY, "shan chong shui fu yi wu lu", []),
    ("柳暗花明又一村", DOMAIN_POETRY, "liu an hua ming you yi cun", []),
    ("大漠孤烟直", DOMAIN_POETRY, "da mo gu yan zhi", []),
    ("长河落日圆", DOMAIN_POETRY, "chang he luo ri yuan", []),
    ("远上寒山石径斜", DOMAIN_POETRY, "yuan shang han shan shi jing xie", ["yuan shang han shan shi jing xia"]),
    ("白云生处有人家", DOMAIN_POETRY, "bai yun sheng chu you ren jia", []),
    ("停车坐爱枫林晚", DOMAIN_POETRY, "ting che zuo ai feng lin wan", []),
    ("霜叶红于二月花", DOMAIN_POETRY, "shuang ye hong yu er yue hua", []),
    ("一骑红尘妃子笑", DOMAIN_POETRY, "yi ji hong chen fei zi xiao", ["yi qi hong chen fei zi xiao"]),
    ("无人知是荔枝来", DOMAIN_POETRY, "wu ren zhi shi li zhi lai", []),
    ("少小离家老大回", DOMAIN_POETRY, "shao xiao li jia lao da hui", []),
    ("乡音无改鬓毛衰", DOMAIN_POETRY, "xiang yin wu gai bin mao cui", ["xiang yin wu gai bin mao shuai"]),
    ("春风又绿江南岸", DOMAIN_POETRY, "chun feng you lv jiang nan an", ["chun feng you lu jiang nan an"]),
    ("明月何时照我还", DOMAIN_POETRY, "ming yue he shi zhao wo huan", ["ming yue he shi zhao wo hai"]),
    ("风吹草低见牛羊", DOMAIN_POETRY, "feng chui cao di xian niu yang", ["feng chui cao di jian niu yang"]),
    ("天苍苍野茫茫", DOMAIN_POETRY, "tian cang cang ye mang mang", []),
    ("采菊东篱下", DOMAIN_POETRY, "cai ju dong li xia", []),
    ("悠然见南山", DOMAIN_POETRY, "you ran jian nan shan", []),
    ("众里寻他千百度", DOMAIN_POETRY, "zhong li xun ta qian bai du", []),
    ("蓦然回首", DOMAIN_POETRY, "mo ran hui shou", []),
    ("那人却在灯火阑珊处", DOMAIN_POETRY, "na ren que zai deng huo lan shan chu", []),
    ("会当凌绝顶", DOMAIN_POETRY, "hui dang ling jue ding", []),
    ("一览众山小", DOMAIN_POETRY, "yi lan zhong shan xiao", []),
    ("无边落木萧萧下", DOMAIN_POETRY, "wu bian luo mu xiao xiao xia", []),
    ("不尽长江滚滚来", DOMAIN_POETRY, "bu jin chang jiang gun gun lai", []),
    ("随风潜入夜", DOMAIN_POETRY, "sui feng qian ru ye", []),
    ("润物细无声", DOMAIN_POETRY, "run wu xi wu sheng", []),
    ("海内存知己", DOMAIN_POETRY, "hai nei cun zhi ji", []),
    ("天涯若比邻", DOMAIN_POETRY, "tian ya ruo bi lin", []),
    ("劝君更尽一杯酒", DOMAIN_POETRY, "quan jun geng jin yi bei jiu", []),
    ("西出阳关无故人", DOMAIN_POETRY, "xi chu yang guan wu gu ren", []),
    ("孤帆远影碧空尽", DOMAIN_POETRY, "gu fan yuan ying bi kong jin", []),
    ("唯见长江天际流", DOMAIN_POETRY, "wei jian chang jiang tian ji liu", []),
    ("两岸猿声啼不住", DOMAIN_POETRY, "liang an yuan sheng ti bu zhu", []),
    ("轻舟已过万重山", DOMAIN_POETRY, "qing zhou yi guo wan chong shan", []),
    ("飞流直下三千尺", DOMAIN_POETRY, "fei liu zhi xia san qian chi", []),
    ("疑是银河落九天", DOMAIN_POETRY, "yi shi yin he luo jiu tian", []),
    ("桃花潭水深千尺", DOMAIN_POETRY, "tao hua tan shui shen qian chi", []),
    ("不及汪伦送我情", DOMAIN_POETRY, "bu ji wang lun song wo qing", []),
    ("人生若只如初见", DOMAIN_POETRY, "ren sheng ruo zhi ru chu jian", []),
    ("何事秋风悲画扇", DOMAIN_POETRY, "he shi qiu feng bei hua shan", []),
    ("曾经沧海难为水", DOMAIN_POETRY, "ceng jing cang hai nan wei shui", []),
    ("除却巫山不是云", DOMAIN_POETRY, "chu que wu shan bu shi yun", []),
    ("身无彩凤双飞翼", DOMAIN_POETRY, "shen wu cai feng shuang fei yi", []),
    ("心有灵犀一点通", DOMAIN_POETRY, "xin you ling xi yi dian tong", []),
    ("春蚕到死丝方尽", DOMAIN_POETRY, "chun can dao si si fang jin", []),
    ("蜡炬成灰泪始干", DOMAIN_POETRY, "la ju cheng hui lei shi gan", []),
    ("何当共剪西窗烛", DOMAIN_POETRY, "he dang gong jian xi chuang zhu", []),
    ("却话巴山夜雨时", DOMAIN_POETRY, "que hua ba shan ye yu shi", []),
    ("此情可待成追忆", DOMAIN_POETRY, "ci qing ke dai cheng zhui yi", []),
    ("只是当时已惘然", DOMAIN_POETRY, "zhi shi dang shi yi wang ran", []),
    ("姑苏城外寒山寺", DOMAIN_POETRY, "gu su cheng wai han shan si", []),
    ("夜半钟声到客船", DOMAIN_POETRY, "ye ban zhong sheng dao ke chuan", []),
    ("月落乌啼霜满天", DOMAIN_POETRY, "yue luo wu ti shuang man tian", []),
    ("江枫渔火对愁眠", DOMAIN_POETRY, "jiang feng yu huo dui chou mian", []),
    ("小荷才露尖尖角", DOMAIN_POETRY, "xiao he cai lu jian jian jiao", []),
    ("早有蜻蜓立上头", DOMAIN_POETRY, "zao you qing ting li shang tou", []),
    ("接天莲叶无穷碧", DOMAIN_POETRY, "jie tian lian ye wu qiong bi", []),
    ("映日荷花别样红", DOMAIN_POETRY, "ying ri he hua bie yang hong", []),
    ("欲把西湖比西子", DOMAIN_POETRY, "yu ba xi hu bi xi zi", []),
    ("淡妆浓抹总相宜", DOMAIN_POETRY, "dan zhuang nong mo zong xiang yi", []),
    ("不识庐山真面目", DOMAIN_POETRY, "bu shi lu shan zhen mian mu", []),
    ("只缘身在此山中", DOMAIN_POETRY, "zhi yuan shen zai ci shan zhong", []),
    ("竹外桃花三两枝", DOMAIN_POETRY, "zhu wai tao hua san liang zhi", []),
    ("春江水暖鸭先知", DOMAIN_POETRY, "chun jiang shui nuan ya xian zhi", []),
    ("人生自古谁无死", DOMAIN_POETRY, "ren sheng zi gu shui wu si", []),
    ("留取丹心照汗青", DOMAIN_POETRY, "liu qu dan xin zhao han qing", []),
    ("王师北定中原日", DOMAIN_POETRY, "wang shi bei ding zhong yuan ri", []),
    ("家祭无忘告乃翁", DOMAIN_POETRY, "jia ji wu wang gao nai weng", []),
    ("僵卧孤村不自哀", DOMAIN_POETRY, "jiang wo gu cun bu zi ai", []),
    ("尚思为国戍轮台", DOMAIN_POETRY, "shang si wei guo shu lun tai", []),
    ("两情若是久长时", DOMAIN_POETRY, "liang qing ruo shi jiu chang shi", []),
    ("又岂在朝朝暮暮", DOMAIN_POETRY, "you qi zai zhao zhao mu mu", []),
    ("大江东去浪淘尽", DOMAIN_POETRY, "da jiang dong qu lang tao jin", []),
    ("千古风流人物", DOMAIN_POETRY, "qian gu feng liu ren wu", []),
    ("莫等闲白了少年头", DOMAIN_POETRY, "mo deng xian bai le shao nian tou", []),
    ("问君能有几多愁", DOMAIN_POETRY, "wen jun neng you ji duo chou", []),
    ("恰似一江春水向东流", DOMAIN_POETRY, "qia si yi jiang chun shui xiang dong liu", []),
    ("寻寻觅觅", DOMAIN_POETRY, "xun xun mi mi", []),
    ("冷冷清清", DOMAIN_POETRY, "leng leng qing qing", []),
    ("凄凄惨惨戚戚", DOMAIN_POETRY, "qi qi can can qi qi", []),
    ("应是绿肥红瘦", DOMAIN_POETRY, "ying shi lv fei hong shou", ["ying shi lu fei hong shou"]),
    ("关关雎鸠", DOMAIN_POETRY, "guan guan ju jiu", []),
    ("在河之洲", DOMAIN_POETRY, "zai he zhi zhou", []),
    ("窈窕淑女", DOMAIN_POETRY, "yao tiao shu nv", []),
    ("君子好逑", DOMAIN_POETRY, "jun zi hao qiu", []),
    ("蒹葭苍苍", DOMAIN_POETRY, "jian jia cang cang", []),
    ("白露为霜", DOMAIN_POETRY, "bai lu wei shuang", []),
    ("所谓伊人", DOMAIN_POETRY, "suo wei yi ren", []),
    ("在水一方", DOMAIN_POETRY, "zai shui yi fang", []),
    ("路漫漫其修远兮", DOMAIN_POETRY, "lu man man qi xiu yuan xi", []),
    ("吾将上下而求索", DOMAIN_POETRY, "wu jiang shang xia er qiu suo", []),
    ("对酒当歌人生几何", DOMAIN_POETRY, "dui jiu dang ge ren sheng ji he", []),
    ("何以解忧唯有杜康", DOMAIN_POETRY, "he yi jie you wei you du kang", []),
    ("老骥伏枥志在千里", DOMAIN_POETRY, "lao ji fu li zhi zai qian li", []),
    ("烈士暮年壮心不已", DOMAIN_POETRY, "lie shi mu nian zhuang xin bu yi", []),
    ("东临碣石以观沧海", DOMAIN_POETRY, "dong lin jie shi yi guan cang hai", []),
    ("日月之行若出其中", DOMAIN_POETRY, "ri yue zhi xing ruo chu qi zhong", []),
    ("星汉灿烂若出其里", DOMAIN_POETRY, "xing han can lan ruo chu qi li", []),
    ("枯藤老树昏鸦", DOMAIN_POETRY, "ku teng lao shu hun ya", []),
    ("小桥流水人家", DOMAIN_POETRY, "xiao qiao liu shui ren jia", []),
    ("古道西风瘦马", DOMAIN_POETRY, "gu dao xi feng shou ma", []),
    ("夕阳西下", DOMAIN_POETRY, "xi yang xi xia", []),
    ("断肠人在天涯", DOMAIN_POETRY, "duan chang ren zai tian ya", []),
]

# Curated idiom variant/polyphone pronunciations
IDIOM_POLYPHONE_OVERRIDES: dict[str, tuple[str, list[str]]] = {
    "锲而不舍": ("qie er bu she", ["qi er bu she"]),
    "虚与委蛇": ("xu yu wei yi", ["xu yu wei she"]),
    "大腹便便": ("da fu pian pian", ["da fu bian bian"]),
    "一暴十寒": ("yi pu shi han", ["yi bao shi han"]),
    "图穷匕见": ("tu qiong bi xian", ["tu qiong bi jian"]),
    "风声鹤唳": ("feng sheng he li", []),
    "草木皆兵": ("cao mu jie bing", []),
    "高屋建瓴": ("gao wu jian ling", []),
    "言之凿凿": ("yan zhi zao zao", []),
    "未雨绸缪": ("wei yu chou mou", []),
    "虎视眈眈": ("hu shi dan dan", []),
    "踌躇满志": ("chou chu man zhi", []),
    "处之泰然": ("chu zhi tai ran", []),
    "披荆斩棘": ("pi jing zhan ji", []),
    "如履薄冰": ("ru lv bo bing", ["ru lu bo bing"]),
    "自怨自艾": ("zi yuan zi yi", ["zi yuan zi ai"]),
    "方兴未艾": ("fang xing wei ai", []),
    "差强人意": ("cha qiang ren yi", []),
    "参差不齐": ("cen ci bu qi", []),
    "量体裁衣": ("liang ti cai yi", []),
    "螳臂当车": ("tang bi dang che", []),
    "安步当车": ("an bu dang che", []),
    "车载斗量": ("che zai dou liang", []),
    "厚积薄发": ("hou ji bo fa", []),
    "博闻强识": ("bo wen qiang zhi", ["bo wen qiang shi"]),
    "一叶扁舟": ("yi ye pian zhou", ["yi ye bian zhou"]),
    "否极泰来": ("pi ji tai lai", ["fou ji tai lai"]),
    "藏头露尾": ("cang tou lu wei", ["cang tou lou wei"]),
    "强词夺理": ("qiang ci duo li", []),
    "强人所难": ("qiang ren suo nan", []),
    "处心积虑": ("chu xin ji lv", ["chu xin ji lu"]),
    "大煞风景": ("da sha feng jing", []),
    "呼天抢地": ("hu tian qiang di", []),
    "戛然而止": ("jia ran er zhi", []),
    "令人发指": ("ling ren fa zhi", []),
    "模棱两可": ("mo leng liang ke", []),
    "宁缺毋滥": ("ning que wu lan", []),
    "屏气凝神": ("bing qi ning shen", ["ping qi ning shen"]),
    "曲高和寡": ("qu gao he gua", []),
    "塞翁失马": ("sai weng shi ma", []),
    "身无长物": ("shen wu chang wu", []),
    "审时度势": ("shen shi duo shi", ["shen shi du shi"]),
    "拾级而上": ("she ji er shang", ["shi ji er shang"]),
    "数见不鲜": ("shuo jian bu xian", ["shu jian bu xian"]),
    "退避三舍": ("tui bi san she", []),
    "味同嚼蜡": ("wei tong jiao la", []),
    "心广体胖": ("xin guang ti pan", ["xin guang ti pang"]),
    "一哄而散": ("yi hong er san", []),
    "饮鸩止渴": ("yin zhen zhi ke", []),
    "纵横捭阖": ("zong heng bai he", []),
    "炙手可热": ("zhi shou ke re", []),
    "越俎代庖": ("yue zu dai pao", []),
    "沐猴而冠": ("mu hou er guan", []),
    "长吁短叹": ("chang xu duan tan", []),
    "大模大样": ("da mu da yang", ["da mo da yang"]),
    "呱呱坠地": ("gu gu zhui di", ["gua gua zhui di"]),
    "冠冕堂皇": ("guan mian tang huang", []),
    "海市蜃楼": ("hai shi shen lou", []),
    "汗流浃背": ("han liu jia bei", []),
    "涸辙之鲋": ("he zhe zhi fu", []),
    "怙恶不悛": ("hu e bu quan", []),
    "绘声绘色": ("hui sheng hui se", []),
    "既往不咎": ("ji wang bu jiu", []),
    "矫揉造作": ("jiao rou zao zuo", []),
    "惊涛骇浪": ("jing tao hai lang", []),
    "咎由自取": ("jiu you zi qu", []),
    "脍炙人口": ("kuai zhi ren kou", []),
    "厉兵秣马": ("li bing mo ma", []),
    "鳞次栉比": ("lin ci zhi bi", []),
    "毛遂自荐": ("mao sui zi jian", []),
    "面面相觑": ("mian mian xiang qu", []),
    "明察秋毫": ("ming cha qiu hao", []),
    "摩肩接踵": ("mo jian jie zhong", []),
    "破釜沉舟": ("po fu chen zhou", []),
    "杞人忧天": ("qi ren you tian", []),
    "千钧一发": ("qian jun yi fa", []),
    "潜移默化": ("qian yi mo hua", []),
    "罄竹难书": ("qing zhu nan shu", []),
    "如火如荼": ("ru huo ru tu", []),
    "杀一儆百": ("sha yi jing bai", []),
    "深恶痛绝": ("shen wu tong jue", ["shen e tong jue"]),
    "同仇敌忾": ("tong chou di kai", []),
    "拓扑": ("tuo pu", []),
    "万马齐喑": ("wan ma qi yin", []),
    "望风披靡": ("wang feng pi mi", []),
    "未雨绸缪": ("wei yu chou mou", []),
    "相形见绌": ("xiang xing jian chu", []),
    "宵衣旰食": ("xiao yi gan shi", []),
    "心照不宣": ("xin zhao bu xuan", []),
    "运筹帷幄": ("yun chou wei wo", []),
    "捉襟见肘": ("zhuo jin jian zhou", []),
    "自惭形秽": ("zi can xing hui", []),
    "暴殄天物": ("bao tian tian wu", []),
    "刚愎自用": ("gang bi zi yong", []),
    "觥筹交错": ("gong chou jiao cuo", []),
    "草菅人命": ("cao jian ren ming", []),
    "稗官野史": ("bai guan ye shi", []),
    "瞠目结舌": ("cheng mu jie she", []),
    "大放厥词": ("da fang jue ci", []),
    "殚精竭虑": ("dan jing jie lv", ["dan jing jie lu"]),
    "风驰电掣": ("feng chi dian che", []),
    "负隅顽抗": ("fu yu wan kang", []),
    "高瞻远瞩": ("gao zhan yuan zhu", []),
    "功亏一篑": ("gong kui yi kui", []),
    "管窥蠡测": ("guan kui li ce", []),
    "鹤立鸡群": ("he li ji qun", []),
    "讳疾忌医": ("hui ji ji yi", []),
    "集腋成裘": ("ji ye cheng qiu", []),
    "缄口不言": ("jian kou bu yan", []),
    "居安思危": ("ju an si wei", []),
    "苦心孤诣": ("ku xin gu yi", []),
    "联袂": ("lian mei", []),
    "美轮美奂": ("mei lun mei huan", []),
    "名副其实": ("ming fu qi shi", []),
    "目不暇接": ("mu bu xia jie", []),
    "南辕北辙": ("nan yuan bei zhe", []),
    "呕心沥血": ("ou xin li xue", []),
    "抛砖引玉": ("pao zhuan yin yu", []),
    "蓬荜生辉": ("peng bi sheng hui", []),
    "鞭辟入里": ("bian pi ru li", []),
    "奇货可居": ("qi huo ke ju", []),
    "气喘吁吁": ("qi chuan xu xu", []),
    "翘首以盼": ("qiao shou yi pan", []),
    "沁人心脾": ("qin ren xin pi", []),
    "曲突徙薪": ("qu tu xi xin", []),
    "人声鼎沸": ("ren sheng ding fei", []),
    "舐犊情深": ("shi du qing shen", []),
    "水落石出": ("shui luo shi chu", []),
    "硕果累累": ("shuo guo lei lei", []),
    "肃然起敬": ("su ran qi jing", []),
    "韬光养晦": ("tao guang yang hui", []),
    "天衣无缝": ("tian yi wu feng", []),
    "提纲挈领": ("ti gang qie ling", []),
    "通宵达旦": ("tong xiao da dan", []),
    "投桃报李": ("tou tao bao li", []),
    "推陈出新": ("tui chen chu xin", []),
    "蔚为壮观": ("wei wei zhuang guan", []),
    "卧薪尝胆": ("wo xin chang dan", []),
    "无稽之谈": ("wu ji zhi tan", []),
    "瑕不掩瑜": ("xia bu yan yu", []),
    "先声夺人": ("xian sheng duo ren", []),
    "栩栩如生": ("xu xu ru sheng", []),
    "循序渐进": ("xun xu jian jin", []),
    "雅俗共赏": ("ya su gong shang", []),
    "一蹴而就": ("yi cu er jiu", []),
    "一脉相承": ("yi mai xiang cheng", []),
    "一视同仁": ("yi shi tong ren", []),
    "怡然自得": ("yi ran zi de", []),
    "因噎废食": ("yin ye fei shi", []),
    "饮水思源": ("yin shui si yuan", []),
    "游刃有余": ("you ren you yu", []),
    "语重心长": ("yu zhong xin chang", []),
    "再接再厉": ("zai jie zai li", []),
    "置若罔闻": ("zhi ruo wang wen", []),
    "众志成城": ("zhong zhi cheng cheng", []),
    "珠联璧合": ("zhu lian bi he", []),
    "孜孜不倦": ("zi zi bu juan", []),
    "座无虚席": ("zuo wu xu xi", []),
}

# Famous Tang/Song poets whose works from poet.tang.* / ci.song.* are high-value
FAMOUS_POETS = {
    "李白", "杜甫", "白居易", "王维", "李商隐", "杜牧", "孟浩然", "王昌龄", "王勃", "岑参",
    "高适", "刘禹锡", "柳宗元", "韩愈", "李贺", "韦应物", "张继", "贺知章", "王之涣", "骆宾王",
    "陈子昂", "张九龄", "张若虚", "王翰", "崔颢", "元稹", "贾岛", "孟郊", "温庭筠", "陆龟蒙",
    "皮日休", "罗隐", "张籍", "王建", "李益", "刘长卿", "钱起", "卢纶", "司空曙", "常建",
    "苏轼", "辛弃疾", "李清照", "柳永", "欧阳修", "晏殊", "晏几道", "秦观", "周邦彦", "陆游",
    "姜夔", "范仲淹", "王安石", "岳飞", "文天祥", "黄庭坚", "杨万里", "范成大", "贺铸", "张孝祥",
    "吴文英", "蒋捷", "张炎", "朱敦儒", "陈亮", "刘克庄", "史达祖", "苏辙", "苏洵", "曾巩",
    "陶渊明", "屈原", "曹操", "曹植", "曹丕", "李煜", "纳兰性德", "马致远", "关汉卿", "白朴", "郑光祖",
}


# ---------------------------------------------------------------------------
# 2. Pinyin & Hant->Hans normalization via macOS Foundation Swift helper
# ---------------------------------------------------------------------------


def strip_tones_to_syllables(toned_pinyin: str) -> list[str]:
    """Convert toned pinyin string like 'lǜ shuǐ qīng shān' -> ['lv', 'shui', 'qing', 'shan']."""
    syllables: list[str] = []
    for raw_tok in re.split(r"[\s,'’]+", toned_pinyin.strip()):
        if not raw_tok:
            continue
        decomp = unicodedata.normalize("NFD", raw_tok.lower())
        out: list[str] = []
        for ch in decomp:
            code = ord(ch)
            if code == 0x0308:  # combining diaeresis (ü)
                if out and out[-1] == "u":
                    out[-1] = "v"
            elif unicodedata.category(ch) != "Mn" and "a" <= ch <= "z":
                out.append(ch)
        syl = "".join(out)
        if not syl:
            continue
        # Normalize j/q/x/y + v -> u; keep lv/nv/lve/nve
        if len(syl) >= 2 and syl[0] in "jqxy" and syl[1] == "v":
            syl = syl[0] + "u" + syl[2:]
        syllables.append(syl)
    return syllables


def syllables_to_keys(syllables: list[str]) -> list[str]:
    """Return primary joined pinyin plus lue/nue aliases if lve/nve present."""
    if not syllables:
        return []
    primary = "".join(syllables)
    keys = [primary]
    if any(s in ("lve", "nve") for s in syllables):
        alt = "".join(
            "lue" if s == "lve" else ("nue" if s == "nve" else s)
            for s in syllables
        )
        if alt != primary:
            keys.append(alt)
    return keys


def syllables_to_abbr(syllables: list[str]) -> str:
    return "".join(s[0] for s in syllables if s)


def batch_swift_convert(texts: list[str]) -> dict[str, tuple[str, list[str]]]:
    """Use compiled Swift Foundation to convert Hant->Hans and Hans->syllables in bulk."""
    unique_texts = sorted(set(t for t in texts if t))
    if not unique_texts:
        return {}

    swift_src = r"""
import Foundation

let data = FileHandle.standardInput.readDataToEndOfFile()
guard let input = String(data: data, encoding: .utf8) else { exit(1) }
let hantHans = StringTransform(rawValue: "Hant-Hans")

var outLines: [String] = []
outLines.reserveCapacity(16384)

for rawLine in input.split(separator: "\n", omittingEmptySubsequences: false) {
    if rawLine.isEmpty { continue }
    let orig = String(rawLine)
    var simp = orig.applyingTransform(hantHans, reverse: false) ?? orig
    // Fix a few classical Hant->Hans quirks where macOS over-simplifies
    simp = simp
        .replacingOccurrences(of: "臺", with: "台")
        .replacingOccurrences(of: "裏", with: "里")
        .replacingOccurrences(of: "爲", with: "为")
        .replacingOccurrences(of: "衆", with: "众")
        .replacingOccurrences(of: "於", with: "于")
        .replacingOccurrences(of: "嶽", with: "岳")
        .replacingOccurrences(of: "峯", with: "峰")
        .replacingOccurrences(of: "喫", with: "吃")
        .replacingOccurrences(of: "牀", with: "床")
        .replacingOccurrences(of: "啓", with: "启")
        .replacingOccurrences(of: "歎", with: "叹")
        .replacingOccurrences(of: "羣", with: "群")
        .replacingOccurrences(of: "煙", with: "烟")
        .replacingOccurrences(of: "窻", with: "窗")
        .replacingOccurrences(of: "窓", with: "窗")
        .replacingOccurrences(of: "迴", with: "回")
        .replacingOccurrences(of: "遊", with: "游")
        .replacingOccurrences(of: "閒", with: "闲")
        .replacingOccurrences(of: "汙", with: "污")
        .replacingOccurrences(of: "汙", with: "污")
        .replacingOccurrences(of: "註", with: "注")
        .replacingOccurrences(of: "祕", with: "秘")
        .replacingOccurrences(of: "綫", with: "线")
        .replacingOccurrences(of: "豔", with: "艳")
        .replacingOccurrences(of: "慼", with: "戚")
        .replacingOccurrences(of: "縴", with: "纤")
        .replacingOccurrences(of: "卻", with: "却")
        .replacingOccurrences(of: "脣", with: "唇")
        .replacingOccurrences(of: "眞", with: "真")
        .replacingOccurrences(of: "値", with: "值")
        .replacingOccurrences(of: "敍", with: "叙")
        .replacingOccurrences(of: "敎", with: "教")
        .replacingOccurrences(of: "溼", with: "湿")
        .replacingOccurrences(of: "溫", with: "温")
        .replacingOccurrences(of: "黃", with: "黄")
        .replacingOccurrences(of: "靑", with: "青")
        .replacingOccurrences(of: "戶", with: "户")
        .replacingOccurrences(of: "隣", with: "邻")
        .replacingOccurrences(of: "纔", with: "才")
        .replacingOccurrences(of: "牕", with: "窗")
        .replacingOccurrences(of: "簷", with: "檐")
        .replacingOccurrences(of: "麪", with: "面")
        .replacingOccurrences(of: "麺", with: "面")
        .replacingOccurrences(of: "樑", with: "梁")
        .replacingOccurrences(of: "覩", with: "睹")
    let latin = simp.applyingTransform(.toLatin, reverse: false) ?? ""
    var syls: [String] = []
    for part in latin.split(separator: " ") {
        var buf = ""
        for sc in String(part).decomposedStringWithCanonicalMapping.unicodeScalars {
            if sc.value == 0x0308 {
                if buf.last == "u" { buf.removeLast(); buf.append("v") }
            } else if sc.properties.generalCategory != .nonspacingMark {
                let c = Character(sc)
                if c >= "a" && c <= "z" {
                    buf.append(c)
                } else if c >= "A" && c <= "Z" {
                    buf.append(c.lowercased())
                }
            }
        }
        if !buf.isEmpty {
            if buf.count >= 2 {
                let first = buf.first!
                let secondIdx = buf.index(after: buf.startIndex)
                if (first == "j" || first == "q" || first == "x" || first == "y") && buf[secondIdx] == "v" {
                    buf.replaceSubrange(secondIdx...secondIdx, with: "u")
                }
            }
            syls.append(buf)
        }
    }
    outLines.append("\(orig)\t\(simp)\t\(syls.joined(separator: " "))")
}
FileHandle.standardOutput.write((outLines.joined(separator: "\n") + "\n").data(using: .utf8)!)
"""

    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "conv.swift"
        bin_path = Path(td) / "conv"
        src.write_text(swift_src, encoding="utf-8")
        subprocess.run(["swiftc", "-O", str(src), "-o", str(bin_path)], check=True)

        result: dict[str, tuple[str, list[str]]] = {}
        chunk_size = 12000
        for i in range(0, len(unique_texts), chunk_size):
            chunk = unique_texts[i : i + chunk_size]
            proc = subprocess.run(
                [str(bin_path)],
                input="\n".join(chunk) + "\n",
                text=True,
                capture_output=True,
                check=True,
            )
            for line in proc.stdout.splitlines():
                parts = line.split("\t")
                if len(parts) == 3:
                    orig, simp, syl_str = parts
                    result[orig] = (simp, syl_str.split(" ") if syl_str else [])
    return result


# ---------------------------------------------------------------------------
# 3. Domain extractors
# ---------------------------------------------------------------------------


def clean_cjk(text: str) -> str:
    return "".join(ch for ch in text if "\u3400" <= ch <= "\u4dbf" or "\u4e00" <= ch <= "\u9fff")


def extract_china_places(corpus_dir: Path) -> list[tuple[str, int, int, bool]]:
    """Return [(raw_name, tier, weight, generate_short_alias)]."""
    div_dir = corpus_dir / "china_divisions"
    items: list[tuple[str, int, int, bool]] = []

    def add(name: str, tier: int, weight: int, short_alias: bool = True) -> None:
        cleaned = clean_cjk(name)
        if 2 <= len(cleaned) <= 12:
            items.append((cleaned, tier, weight, short_alias))

    # 1. Provinces (31)
    for row in json.loads((div_dir / "provinces.json").read_text(encoding="utf-8")):
        name = row["name"]
        add(name, 1, 10000, True)
        for suf in ("壮族自治区", "回族自治区", "维吾尔自治区", "自治区", "特别行政区", "省", "市"):
            if name.endswith(suf) and len(name) - len(suf) >= 2:
                add(name[: -len(suf)], 1, 9800, False)
                break

    # 2. Cities (342)
    skip_city_names = {"市辖区", "县", "省直辖县级行政区划", "自治区直辖县级行政区划"}
    for row in json.loads((div_dir / "cities.json").read_text(encoding="utf-8")):
        name = row["name"]
        if name in skip_city_names:
            continue
        add(name, 1, 9000, True)
        for suf in (
            "土家族苗族自治州", "布依族苗族自治州", "苗族侗族自治州", "哈尼族彝族自治州",
            "壮族苗族自治州", "傣族景颇族自治州", "白族自治州", "傣族自治州", "彝族自治州",
            "藏族羌族自治州", "藏族自治州", "蒙古族藏族自治州", "朝鲜族自治州", "回族自治州",
            "哈萨克自治州", "柯尔克孜自治州", "蒙古自治州", "傈僳族自治州", "自治州",
            "地区", "盟", "市",
        ):
            if name.endswith(suf) and len(name) - len(suf) >= 2:
                add(name[: -len(suf)], 1, 8800, False)
                break

    # 3. Areas / Counties / Districts (2,978)
    for row in json.loads((div_dir / "areas.json").read_text(encoding="utf-8")):
        name = row["name"]
        if name in skip_city_names:
            continue
        add(name, 1, 7800, True)
        # Generate short name for districts/counties >= 3 chars (e.g. 余杭区 -> 余杭, 康定市 -> 康定)
        for suf in (
            "自治县", "自治旗", "林区", "特区", "新区", "矿区", "郊区", "城区", "区", "县", "市", "旗"
        ):
            if name.endswith(suf) and len(name) - len(suf) >= 2:
                short = name[: -len(suf)]
                # Avoid overly generic 2-char administrative labels colliding with everyday words
                if short not in {"市辖", "直辖", "开发", "高新", "经济", "新", "老", "城", "郊", "矿", "东", "西", "南", "北", "中"}:
                    # Short county names get tier 2 so everyday daily words in lexicon.json keep #1 when appropriate
                    add(short, 2, 6500, False)
                break

    # 4. HK / MO / TW
    hkmotw = json.loads((div_dir / "HK-MO-TW.json").read_text(encoding="utf-8"))
    def walk_hkmotw(node: object, depth: int) -> None:
        if isinstance(node, dict):
            for k, v in node.items():
                add(k, 1 if depth <= 1 else 2, 9200 - depth * 900, False)
                for suf in ("特别行政区", "省", "市", "区", "县", "乡", "镇"):
                    if k.endswith(suf) and len(k) - len(suf) >= 2:
                        add(k[: -len(suf)], 1 if depth <= 1 else 2, 8600 - depth * 900, False)
                        break
                walk_hkmotw(v, depth + 1)
        elif isinstance(node, list):
            for x in node:
                if isinstance(x, str):
                    add(x, 2, 7200 - depth * 400, False)
                    for suf in ("区", "市", "县", "镇", "乡"):
                        if x.endswith(suf) and len(x) - len(suf) >= 2:
                            add(x[: -len(suf)], 2, 6200 - depth * 400, False)
                            break
                else:
                    walk_hkmotw(x, depth + 1)
    walk_hkmotw(hkmotw, 0)

    # 5. Streets / Townships (41,352)
    generic_street_skip = {
        "街道", "镇", "乡", "直属", "虚拟街道", "虚拟镇", "虚拟乡", "开发区", "工业园区",
        "高新区", "经济开发区", "工业区", "城区", "城关镇", "城关街道", "城东街道", "城西街道",
        "城南街道", "城北街道", "城中街道",
    }
    for row in json.loads((div_dir / "streets.json").read_text(encoding="utf-8")):
        raw = row["name"].strip()
        if not raw or raw in generic_street_skip or "虚拟" in raw or "类似" in raw:
            continue
        # Clean suffixes like "办事处" for natural typing ("西湖街道办事处" -> "西湖街道")
        normalized = raw
        if normalized.endswith("街道办事处"):
            normalized = normalized[:-3]
        elif normalized.endswith("办事处") and len(normalized) >= 5:
            normalized = normalized[:-3]
        if len(clean_cjk(normalized)) < 2 or len(clean_cjk(normalized)) > 10:
            continue
        add(normalized, 2, 4200, False)
        # For distinctive 3+ char town names ending in 镇/乡/苏木 (e.g. 横店镇 -> 横店, 西塘镇 -> 西塘)
        for suf in ("街道", "镇", "乡", "苏木"):
            if normalized.endswith(suf):
                stem = normalized[: -len(suf)]
                if 2 <= len(clean_cjk(stem)) <= 5:
                    # Put stripped township stems in tier 3 so they NEVER displace everyday 2-char words
                    add(stem, 3, 2200, False)
                break

    # 6. Curated China landmarks, 5A scenic spots, commercial hubs, mountains, rivers
    for place in CURATED_CHINA_LANDMARKS:
        add(place, 1, 8500, False)

    # 7. Ensure every key in CHINA_PLACE_POLYPHONES is present at tier 1
    for place in CHINA_PLACE_POLYPHONES:
        add(place, 1, 8900, False)

    return items


def extract_idioms(corpus_dir: Path) -> tuple[list[tuple[str, list[str], str, int, int]], list[str]]:
    """Return ([(word, syllables, abbr, tier, weight)], [words_needing_swift_pinyin])."""
    thuocl_freq: dict[str, int] = {}
    thuocl_path = corpus_dir / "thuocl" / "THUOCL_chengyu.txt"
    if thuocl_path.exists():
        for line in thuocl_path.read_text(encoding="utf-8").splitlines():
            parts = line.split("\t")
            if len(parts) >= 2:
                w = parts[0].strip()
                try:
                    freq = int(parts[1].strip())
                except ValueError:
                    freq = 1
                if w:
                    thuocl_freq[w] = max(thuocl_freq.get(w, 0), freq)

    idiom_rows = json.loads((corpus_dir / "idioms" / "idiom.json").read_text(encoding="utf-8"))
    parsed: list[tuple[str, list[str], str, int, int]] = []
    seen_words: set[str] = set()

    for row in idiom_rows:
        raw_word = row.get("word", "").strip()
        # Handle idioms with comma like "一失足成千古恨，再回头已百年身" -> skip > 10 chars or split
        word = clean_cjk(raw_word)
        if not (3 <= len(word) <= 10):
            continue
        if word in seen_words:
            continue
        seen_words.add(word)

        freq = thuocl_freq.get(word, 0)
        if freq >= 500:
            tier, weight = 1, 9000 + min(freq // 50, 950)
        elif freq > 0:
            tier, weight = 1, 7600 + min(freq * 2, 1200)
        else:
            tier, weight = 2, 5200

        if word in IDIOM_POLYPHONE_OVERRIDES:
            primary_syls = IDIOM_POLYPHONE_OVERRIDES[word][0].split()
            tier = 1
            weight = max(weight, 8600)
        else:
            primary_syls = strip_tones_to_syllables(row.get("pinyin", ""))

        if len(primary_syls) != len(word):
            continue

        # Only generate 4-char abbreviation for tier-1 (high-frequency) 4-char idioms so abbr table stays clean
        abbr = syllables_to_abbr(primary_syls) if (len(word) == 4 and tier == 1) else ""
        parsed.append((word, primary_syls, abbr, tier, weight))

        # Add curated tolerant alternate readings at tier 2
        if word in IDIOM_POLYPHONE_OVERRIDES:
            for alt_str in IDIOM_POLYPHONE_OVERRIDES[word][1]:
                alt_syls = alt_str.split()
                if len(alt_syls) == len(word):
                    parsed.append((word, alt_syls, "", 2, weight - 800))

    # Add any THUOCL idioms not present in chinese-xinhua
    extra_words: list[str] = []
    for w, freq in thuocl_freq.items():
        cw = clean_cjk(w)
        if 4 <= len(cw) <= 8 and cw not in seen_words:
            seen_words.add(cw)
            extra_words.append(cw)

    # Ensure every override idiom is included even if missed
    for w, (syl_str, alt_list) in IDIOM_POLYPHONE_OVERRIDES.items():
        if w not in seen_words:
            seen_words.add(w)
            syls = syl_str.split()
            if len(syls) == len(w):
                abbr = syllables_to_abbr(syls) if len(w) == 4 else ""
                parsed.append((w, syls, abbr, 1, 8800))
                for alt_str in alt_list:
                    alt_syls = alt_str.split()
                    if len(alt_syls) == len(w):
                        parsed.append((w, alt_syls, "", 2, 7800))

    return parsed, extra_words


def split_clauses(text: str) -> list[str]:
    clauses: list[str] = []
    for seg in CLAUSE_SPLIT_RE.split(text):
        c = clean_cjk(seg)
        if c:
            clauses.append(c)
    return clauses


def extract_classical_and_poetry(
    corpus_dir: Path,
) -> tuple[
    list[tuple[str, int, int, int]],  # (raw_text, domain, tier, weight)
    list[tuple[str, str, int, int]],  # (prev_raw, next_raw, domain, weight) continuations
]:
    entries: list[tuple[str, int, int, int]] = []
    conts: list[tuple[str, str, int, int]] = []

    def add_paragraphs(
        paragraphs: list[str],
        domain: int,
        tier: int,
        weight: int,
        min_len: int = 4,
        max_len: int = 12,
        record_cont: bool = True,
    ) -> None:
        all_clauses: list[str] = []
        for p in paragraphs:
            if not isinstance(p, str):
                continue
            cs = split_clauses(p)
            all_clauses.extend(cs)
            for c in cs:
                if min_len <= len(c) <= max_len:
                    entries.append((c, domain, tier, weight))
        if record_cont:
            for a, b in zip(all_clauses, all_clauses[1:]):
                if 3 <= len(a) <= 10 and 3 <= len(b) <= 10:
                    conts.append((a, b, domain, weight))

    # --- A. Classical Chinese corpora ---
    # 1. Lunyu, Daxue, Zhongyong, Mengzi
    for fname, tier, wt in [
        ("poetry/lunyu.json", 1, 8600),
        ("classical/daxue.json", 1, 8500),
        ("classical/zhongyong.json", 1, 8400),
        ("classical/mengzi.json", 1, 8300),
    ]:
        p = corpus_dir / fname
        if not p.exists():
            continue
        data = json.loads(p.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            add_paragraphs(data.get("paragraphs", []), DOMAIN_CLASSICAL, tier, wt, min_len=3, max_len=12)
        elif isinstance(data, list):
            for item in data:
                add_paragraphs(item.get("paragraphs", []), DOMAIN_CLASSICAL, tier, wt, min_len=3, max_len=12)

    # 2. Mengxue classics (SanZiJing, QianZiWen, DiZiGui, ZengGuangXianWen, ShengLvQiMeng, YouXueQiongLin, ZhuZiJiaXun)
    for fname, tier, wt in [
        ("classical/sanzijing.json", 1, 8700),
        ("classical/qianziwen.json", 1, 8600),
        ("classical/dizigui.json", 1, 8400),
        ("classical/zengguangxianwen.json", 1, 8500),
        ("classical/shenglvqimeng.json", 1, 8200),
        ("classical/youxueqionglin.json", 2, 7600),
        ("classical/zhuzijiaxun.json", 1, 8200),
    ]:
        p = corpus_dir / fname
        if not p.exists():
            continue
        data = json.loads(p.read_text(encoding="utf-8"))
        if "paragraphs" in data and isinstance(data["paragraphs"], list):
            add_paragraphs(data["paragraphs"], DOMAIN_CLASSICAL, tier, wt, min_len=3, max_len=12)
        elif "content" in data and isinstance(data["content"], list):
            for sec in data["content"]:
                if isinstance(sec, dict):
                    if isinstance(sec.get("paragraphs"), list):
                        add_paragraphs(sec["paragraphs"], DOMAIN_CLASSICAL, tier, wt, min_len=3, max_len=12)
                    if isinstance(sec.get("content"), list):
                        for sub in sec["content"]:
                            if isinstance(sub, dict) and isinstance(sub.get("paragraphs"), list):
                                add_paragraphs(sub["paragraphs"], DOMAIN_CLASSICAL, tier, wt, min_len=3, max_len=12)

    # 3. GuWenGuanZhi (古文观止) — extract classic clauses + frequent 2-3 char classical expressions
    gw_path = corpus_dir / "classical" / "guwenguanzhi.json"
    classical_bigram_counter: Counter[str] = Counter()
    if gw_path.exists():
        gw = json.loads(gw_path.read_text(encoding="utf-8"))
        for vol in gw.get("content", []):
            for essay in vol.get("content", []):
                title = essay.get("chapter", "")
                if title and 2 <= len(clean_cjk(title)) <= 10:
                    entries.append((clean_cjk(title), DOMAIN_CLASSICAL, 1, 8200))
                paras = essay.get("paragraphs", [])
                add_paragraphs(paras, DOMAIN_CLASSICAL, 2, 7200, min_len=4, max_len=10, record_cont=True)
                # Count recurring 2-3 char classical clauses/phrases across GuWenGuanZhi
                for p in paras:
                    for c in split_clauses(p):
                        if 2 <= len(c) <= 4:
                            classical_bigram_counter[c] += 1

    # Add recurring 2-4 char classical clauses appearing >= 3 times in 古文观止
    for phrase, cnt in classical_bigram_counter.most_common(4500):
        if cnt >= 2 and 2 <= len(phrase) <= 4:
            entries.append((phrase, DOMAIN_CLASSICAL, 2, 6200 + min(cnt * 40, 1400)))

    # --- B. Classic Poetry corpora ---
    # 1. Core must-know anthologies (Tier 1)
    core_poetry_files = [
        ("poetry/tang300.json", 1, 9200),
        ("poetry/songci300.json", 1, 9100),
        ("poetry_extra/shuimotangshi.json", 1, 9200),
        ("poetry_extra/qianjiashi.json", 1, 8900),
        ("poetry_extra/tang300_mengxue.json", 1, 9000),
        ("poetry/shijing.json", 1, 8800),
        ("poetry/chuci.json", 1, 8700),
        ("poetry_extra/caocao.json", 1, 8800),
        ("poetry_extra/nantang.json", 1, 8800),
        ("poetry_extra/nalan.json", 1, 8700),
        ("poetry_extra/huajianji1.json", 2, 7600),
    ]
    for fname, tier, wt in core_poetry_files:
        p = corpus_dir / fname
        if not p.exists():
            continue
        data = json.loads(p.read_text(encoding="utf-8"))
        if isinstance(data, dict) and isinstance(data.get("content"), list):
            # tang300_mengxue nested format
            for sec in data["content"]:
                for poem in sec.get("content", []):
                    title = clean_cjk(poem.get("chapter", "") or poem.get("title", ""))
                    if 2 <= len(title) <= 8:
                        entries.append((title, DOMAIN_POETRY, tier, wt - 300))
                    add_paragraphs(poem.get("paragraphs", []), DOMAIN_POETRY, tier, wt, min_len=4, max_len=12)
        elif isinstance(data, list):
            for item in data:
                if not isinstance(item, dict):
                    continue
                for tk in ("title", "rhythmic"):
                    tval = clean_cjk(item.get(tk, "") or "")
                    if 2 <= len(tval) <= 8:
                        entries.append((tval, DOMAIN_POETRY, tier, wt - 400))
                paras = item.get("paragraphs") or item.get("content") or item.get("para") or []
                if isinstance(paras, list):
                    add_paragraphs(paras, DOMAIN_POETRY, tier, wt, min_len=4, max_len=12)

    # 2. THUOCL_poem.txt (13,703 frequency-ranked famous poetry & classical verses!)
    thuocl_poem_path = corpus_dir / "thuocl" / "THUOCL_poem.txt"
    if thuocl_poem_path.exists():
        for line in thuocl_poem_path.read_text(encoding="utf-8").splitlines():
            parts = line.split("\t")
            if not parts:
                continue
            w = clean_cjk(parts[0].strip())
            if not (4 <= len(w) <= 12):
                continue
            try:
                freq = int(parts[1].strip()) if len(parts) >= 2 else 10
            except ValueError:
                freq = 10
            tier = 1 if freq >= 20 else 2
            wt = 8200 + min(freq * 2, 1600) if tier == 1 else 6800 + min(freq * 20, 1000)
            entries.append((w, DOMAIN_POETRY, tier, wt))

    # 3. Yuan Qu (select concise 4-9 char lines, capped to keep quality crisp)
    yq_path = corpus_dir / "poetry" / "yuanqu.json"
    if yq_path.exists():
        yq = json.loads(yq_path.read_text(encoding="utf-8"))
        yq_count = 0
        for item in yq:
            author = item.get("author", "")
            is_famous = author in FAMOUS_POETS
            if not is_famous and yq_count >= 1200:
                continue
            paras = item.get("paragraphs", [])
            add_paragraphs(
                paras,
                DOMAIN_POETRY,
                1 if is_famous else 2,
                8200 if is_famous else 6400,
                min_len=4,
                max_len=10,
                record_cont=is_famous,
            )
            yq_count += 1

    # 4. Famous poets from Tang/Song shards (poet.tang.*.json & ci.song.*.json)
    extra_dir = corpus_dir / "poetry_extra"
    for p in sorted(extra_dir.glob("poet.tang.*.json")) + sorted(extra_dir.glob("ci.song.*.json")):
        data = json.loads(p.read_text(encoding="utf-8"))
        for item in data:
            author = item.get("author", "")
            # We'll match both simplified & traditional later, or include well-known authors directly
            # Convert only works of famous poets + a curated sample of well-structured 5/7-char couplets
            paras = item.get("paragraphs", [])
            if not paras or len(paras) > 16:
                continue
            # Keep if famous author (checked after Hant->Hans or direct match)
            if author in FAMOUS_POETS or author in {
                "李白", "杜甫", "白居易", "王維", "李商隱", "杜牧", "孟浩然", "王昌齡",
                "劉禹錫", "柳宗元", "韓愈", "韋應物", "張繼", "賀知章", "蘇軾", "辛棄疾",
                "李清照", "柳永", "歐陽修", "晏殊", "晏幾道", "秦觀", "周邦彥", "陸游",
                "姜夔", "范仲淹", "王安石", "岳飛", "文天祥", "黃庭堅", "楊萬里", "范成大",
                "駱賓王", "張九齡", "陳子昂", "岑參", "高適", "元稹", "賈島", "孟郊",
                "溫庭筠", "羅隱", "張籍", "劉長卿", "盧綸", "王之渙", "崔顥", "李賀",
            }:
                add_paragraphs(paras, DOMAIN_POETRY, 2, 7500, min_len=5, max_len=9, record_cont=True)

    return entries, conts


# ---------------------------------------------------------------------------
# 4. Build SQLite Database
# ---------------------------------------------------------------------------


def build_database(corpus_dir: Path, output_db: Path, output_licenses: Path) -> None:
    print(f"[1/6] Extracting corpora from {corpus_dir} ...")
    raw_places = extract_china_places(corpus_dir)
    parsed_idioms, extra_idiom_words = extract_idioms(corpus_dir)
    raw_lit_entries, raw_lit_conts = extract_classical_and_poetry(corpus_dir)

    print(
        f"  Raw counts -> places: {len(raw_places)}, idioms: {len(parsed_idioms)} (+{len(extra_idiom_words)} extra), "
        f"classical/poetry: {len(raw_lit_entries)}, continuations: {len(raw_lit_conts)}"
    )

    # Collect all strings requiring Swift Hant->Hans + pinyin conversion
    to_convert: set[str] = set()
    for name, _, _, _ in raw_places:
        if name not in CHINA_PLACE_POLYPHONES:
            to_convert.add(name)
    for w in extra_idiom_words:
        to_convert.add(w)
    for text, _, _, _ in raw_lit_entries:
        to_convert.add(text)
    for prev_t, next_t, _, _ in raw_lit_conts:
        to_convert.add(prev_t)
        to_convert.add(next_t)

    print(f"[2/6] Running Swift Foundation Hant->Hans & Pinyin conversion on {len(to_convert)} unique strings ...")
    conv_map = batch_swift_convert(list(to_convert))
    print(f"  Converted {len(conv_map)} strings.")

    # Dedup store: (pinyin, word, domain) -> (abbr, tier, weight)
    entry_store: dict[tuple[str, str, int], tuple[str, int, int]] = {}

    def put_entry(pinyin: str, abbr: str, word: str, domain: int, tier: int, weight: int) -> None:
        if not pinyin or not word or not CJK_RE.match(word):
            return
        if len(pinyin) > 96:
            return
        k = (pinyin, word, domain)
        prev = entry_store.get(k)
        if prev is None:
            entry_store[k] = (abbr, tier, weight)
        else:
            p_abbr, p_tier, p_weight = prev
            best_abbr = p_abbr or abbr
            best_tier = min(p_tier, tier)
            best_weight = max(p_weight, weight)
            entry_store[k] = (best_abbr, best_tier, best_weight)

    def register_word(
        word: str,
        syllables: list[str],
        domain: int,
        tier: int,
        weight: int,
        allow_abbr: bool = False,
    ) -> None:
        if not word or len(syllables) != len(word):
            return
        abbr = syllables_to_abbr(syllables) if allow_abbr else ""
        for idx, py in enumerate(syllables_to_keys(syllables)):
            put_entry(py, abbr if idx == 0 else "", word, domain, tier, weight)

    print("[3/6] Normalizing & indexing all 4 domains ...")

    # --- Domain 1: China Places ---
    for raw_name, tier, weight, _ in raw_places:
        if raw_name in CHINA_PLACE_POLYPHONES:
            std_str, alts = CHINA_PLACE_POLYPHONES[raw_name]
            std_syls = std_str.split()
            allow_abbr = (len(raw_name) >= 4 and tier == 1)
            register_word(raw_name, std_syls, DOMAIN_CHINA_PLACES, tier, weight, allow_abbr=allow_abbr)
            for alt_str in alts:
                alt_syls = alt_str.split()
                register_word(raw_name, alt_syls, DOMAIN_CHINA_PLACES, min(3, tier + 1), max(1500, weight - 1500), allow_abbr=False)
        else:
            conv = conv_map.get(raw_name)
            if not conv:
                continue
            simp, syls = conv
            if simp in CHINA_PLACE_POLYPHONES:
                std_str, alts = CHINA_PLACE_POLYPHONES[simp]
                std_syls = std_str.split()
                register_word(simp, std_syls, DOMAIN_CHINA_PLACES, tier, weight, allow_abbr=(len(simp) >= 4 and tier == 1))
                for alt_str in alts:
                    register_word(simp, alt_str.split(), DOMAIN_CHINA_PLACES, min(3, tier + 1), max(1500, weight - 1500), allow_abbr=False)
            else:
                # Apply prefix polyphone substitution for townships under polyphone districts/cities (e.g. "番禺xxx")
                replaced = False
                for prefix, (p_std, p_alts) in CHINA_PLACE_POLYPHONES.items():
                    if len(prefix) >= 2 and simp.startswith(prefix) and len(simp) > len(prefix):
                        p_syls = p_std.split()
                        if len(syls) == len(simp):
                            fixed_syls = p_syls + syls[len(prefix) :]
                            register_word(simp, fixed_syls, DOMAIN_CHINA_PLACES, tier, weight, allow_abbr=False)
                            for alt_str in p_alts:
                                register_word(
                                    simp,
                                    alt_str.split() + syls[len(prefix) :],
                                    DOMAIN_CHINA_PLACES,
                                    3,
                                    max(1200, weight - 1200),
                                    allow_abbr=False,
                                )
                            replaced = True
                            break
                if not replaced:
                    allow_abbr = (len(simp) >= 4 and tier == 1)
                    register_word(simp, syls, DOMAIN_CHINA_PLACES, tier, weight, allow_abbr=allow_abbr)

    # --- Domain 2: Idioms ---
    for word, syls, abbr, tier, weight in parsed_idioms:
        for idx, py in enumerate(syllables_to_keys(syls)):
            put_entry(py, abbr if idx == 0 else "", word, DOMAIN_IDIOMS, tier, weight)

    for w in extra_idiom_words:
        conv = conv_map.get(w)
        if not conv:
            continue
        simp, syls = conv
        register_word(simp, syls, DOMAIN_IDIOMS, 2, 5800, allow_abbr=False)

    # --- Domain 3 & 4: Classical Chinese & Poetry ---
    # 3a. Curated high-frequency classical vocabulary (Tier 1)
    for word, syl_str in CURATED_CLASSICAL_VOCAB:
        syls = syl_str.split() if syl_str else []
        allow_abbr = len(word) >= 4
        register_word(word, syls, DOMAIN_CLASSICAL, 1, 9000, allow_abbr=allow_abbr)

    # 3b. Curated famous quotes with guaranteed dual readings (Tier 1, highest weight)
    for word, domain, primary_str, alt_list in CURATED_CLASSIC_QUOTES:
        p_syls = primary_str.split()
        allow_abbr = 4 <= len(word) <= 10
        register_word(word, p_syls, domain, 1, 9900, allow_abbr=allow_abbr)
        for alt_str in alt_list:
            alt_syls = alt_str.split()
            register_word(word, alt_syls, domain, 1, 9400, allow_abbr=False)

    # 3c. Corpus-extracted classical & poetry entries
    for raw_text, domain, tier, weight in raw_lit_entries:
        conv = conv_map.get(raw_text)
        if not conv:
            continue
        simp, syls = conv
        if len(simp) != len(syls):
            continue
        # Only emit initial-letter abbreviations for tier-1 classic 5-8 char verses
        allow_abbr = (tier == 1 and 5 <= len(simp) <= 8)
        register_word(simp, syls, domain, tier, weight, allow_abbr=allow_abbr)

    # --- Continuations (prev_text -> next_text) ---
    cont_store: dict[tuple[str, str, int], tuple[str, str, int]] = {}

    def put_cont(prev_t: str, next_t: str, next_syls: list[str], domain: int, weight: int) -> None:
        if not (3 <= len(prev_t) <= 10 and 3 <= len(next_t) <= 10):
            return
        if prev_t == next_t or len(next_syls) != len(next_t):
            return
        if not (CJK_RE.match(prev_t) and CJK_RE.match(next_t)):
            return
        next_py = "".join(next_syls)
        next_abbr = syllables_to_abbr(next_syls)
        k = (prev_t, next_t, domain)
        prev_val = cont_store.get(k)
        if prev_val is None or weight > prev_val[2]:
            cont_store[k] = (next_py, next_abbr, weight)

    # Curated canonical continuation pairs (guaranteed high priority)
    curated_pairs: list[tuple[str, str, int]] = [
        ("床前明月光", "疑是地上霜", DOMAIN_POETRY),
        ("疑是地上霜", "举头望明月", DOMAIN_POETRY),
        ("举头望明月", "低头思故乡", DOMAIN_POETRY),
        ("春眠不觉晓", "处处闻啼鸟", DOMAIN_POETRY),
        ("处处闻啼鸟", "夜来风雨声", DOMAIN_POETRY),
        ("夜来风雨声", "花落知多少", DOMAIN_POETRY),
        ("白日依山尽", "黄河入海流", DOMAIN_POETRY),
        ("黄河入海流", "欲穷千里目", DOMAIN_POETRY),
        ("欲穷千里目", "更上一层楼", DOMAIN_POETRY),
        ("天生我材必有用", "千金散尽还复来", DOMAIN_POETRY),
        ("长风破浪会有时", "直挂云帆济沧海", DOMAIN_POETRY),
        ("明月几时有", "把酒问青天", DOMAIN_POETRY),
        ("但愿人长久", "千里共婵娟", DOMAIN_POETRY),
        ("人有悲欢离合", "月有阴晴圆缺", DOMAIN_POETRY),
        ("海上生明月", "天涯共此时", DOMAIN_POETRY),
        ("山重水复疑无路", "柳暗花明又一村", DOMAIN_POETRY),
        ("大漠孤烟直", "长河落日圆", DOMAIN_POETRY),
        ("远上寒山石径斜", "白云生处有人家", DOMAIN_POETRY),
        ("停车坐爱枫林晚", "霜叶红于二月花", DOMAIN_POETRY),
        ("一骑红尘妃子笑", "无人知是荔枝来", DOMAIN_POETRY),
        ("少小离家老大回", "乡音无改鬓毛衰", DOMAIN_POETRY),
        ("春风又绿江南岸", "明月何时照我还", DOMAIN_POETRY),
        ("天苍苍野茫茫", "风吹草低见牛羊", DOMAIN_POETRY),
        ("采菊东篱下", "悠然见南山", DOMAIN_POETRY),
        ("会当凌绝顶", "一览众山小", DOMAIN_POETRY),
        ("无边落木萧萧下", "不尽长江滚滚来", DOMAIN_POETRY),
        ("随风潜入夜", "润物细无声", DOMAIN_POETRY),
        ("海内存知己", "天涯若比邻", DOMAIN_POETRY),
        ("劝君更尽一杯酒", "西出阳关无故人", DOMAIN_POETRY),
        ("孤帆远影碧空尽", "唯见长江天际流", DOMAIN_POETRY),
        ("两岸猿声啼不住", "轻舟已过万重山", DOMAIN_POETRY),
        ("飞流直下三千尺", "疑是银河落九天", DOMAIN_POETRY),
        ("桃花潭水深千尺", "不及汪伦送我情", DOMAIN_POETRY),
        ("人生若只如初见", "何事秋风悲画扇", DOMAIN_POETRY),
        ("曾经沧海难为水", "除却巫山不是云", DOMAIN_POETRY),
        ("身无彩凤双飞翼", "心有灵犀一点通", DOMAIN_POETRY),
        ("春蚕到死丝方尽", "蜡炬成灰泪始干", DOMAIN_POETRY),
        ("何当共剪西窗烛", "却话巴山夜雨时", DOMAIN_POETRY),
        ("此情可待成追忆", "只是当时已惘然", DOMAIN_POETRY),
        ("姑苏城外寒山寺", "夜半钟声到客船", DOMAIN_POETRY),
        ("月落乌啼霜满天", "江枫渔火对愁眠", DOMAIN_POETRY),
        ("小荷才露尖尖角", "早有蜻蜓立上头", DOMAIN_POETRY),
        ("接天莲叶无穷碧", "映日荷花别样红", DOMAIN_POETRY),
        ("欲把西湖比西子", "淡妆浓抹总相宜", DOMAIN_POETRY),
        ("不识庐山真面目", "只缘身在此山中", DOMAIN_POETRY),
        ("竹外桃花三两枝", "春江水暖鸭先知", DOMAIN_POETRY),
        ("人生自古谁无死", "留取丹心照汗青", DOMAIN_POETRY),
        ("两情若是久长时", "又岂在朝朝暮暮", DOMAIN_POETRY),
        ("关关雎鸠", "在河之洲", DOMAIN_POETRY),
        ("窈窕淑女", "君子好逑", DOMAIN_POETRY),
        ("蒹葭苍苍", "白露为霜", DOMAIN_POETRY),
        ("所谓伊人", "在水一方", DOMAIN_POETRY),
        ("路漫漫其修远兮", "吾将上下而求索", DOMAIN_POETRY),
        ("学而时习之", "不亦说乎", DOMAIN_CLASSICAL),
        ("有朋自远方来", "不亦乐乎", DOMAIN_CLASSICAL),
        ("己所不欲", "勿施于人", DOMAIN_CLASSICAL),
        ("落霞与孤鹜齐飞", "秋水共长天一色", DOMAIN_CLASSICAL),
        ("先天下之忧而忧", "后天下之乐而乐", DOMAIN_CLASSICAL),
        ("出淤泥而不染", "濯清涟而不妖", DOMAIN_CLASSICAL),
        ("山不在高有仙则名", "水不在深有龙则灵", DOMAIN_CLASSICAL),
        ("苔痕上阶绿", "草色入帘青", DOMAIN_CLASSICAL),
        ("谈笑有鸿儒", "往来无白丁", DOMAIN_CLASSICAL),
        ("业精于勤荒于嬉", "行成于思毁于随", DOMAIN_CLASSICAL),
        ("非淡泊无以明志", "非宁静无以致远", DOMAIN_CLASSICAL),
    ]
    quote_syl_lookup = {w: primary.split() for w, _, primary, _ in CURATED_CLASSIC_QUOTES}
    for prev_t, next_t, dom in curated_pairs:
        nsyls = quote_syl_lookup.get(next_t)
        if not nsyls and next_t in conv_map:
            nsyls = conv_map[next_t][1]
        if nsyls:
            put_cont(prev_t, next_t, nsyls, dom, 9900)

    for prev_raw, next_raw, dom, weight in raw_lit_conts:
        pc = conv_map.get(prev_raw)
        nc = conv_map.get(next_raw)
        if not pc or not nc:
            continue
        put_cont(pc[0], nc[0], nc[1], dom, weight)

    # Stats per domain (unique words)
    words_by_domain: dict[int, set[str]] = defaultdict(set)
    for (_, word, dom) in entry_store:
        words_by_domain[dom].add(word)

    total_rows = len(entry_store)
    total_conts = len(cont_store)
    print(
        f"[4/6] Writing SQLite database ({total_rows} index rows, {total_conts} continuations) ...\n"
        f"  Unique words -> China places: {len(words_by_domain[DOMAIN_CHINA_PLACES])}, "
        f"Idioms: {len(words_by_domain[DOMAIN_IDIOMS])}, "
        f"Classical: {len(words_by_domain[DOMAIN_CLASSICAL])}, "
        f"Poetry: {len(words_by_domain[DOMAIN_POETRY])}"
    )

    tmp_db = output_db.with_suffix(".sqlite.tmp")
    if tmp_db.exists():
        tmp_db.unlink()

    conn = sqlite3.connect(str(tmp_db))
    try:
        conn.execute("PRAGMA page_size = 4096;")
        conn.execute("PRAGMA journal_mode = OFF;")
        conn.execute("PRAGMA synchronous = OFF;")
        conn.execute("PRAGMA temp_store = MEMORY;")

        conn.executescript(
            """
            CREATE TABLE entries (
                pinyin TEXT NOT NULL,
                abbr   TEXT NOT NULL,
                word   TEXT NOT NULL,
                domain INTEGER NOT NULL,
                tier   INTEGER NOT NULL,
                weight INTEGER NOT NULL
            );

            CREATE TABLE continuations (
                prev_text   TEXT NOT NULL,
                next_text   TEXT NOT NULL,
                next_pinyin TEXT NOT NULL,
                next_abbr   TEXT NOT NULL,
                domain      INTEGER NOT NULL,
                weight      INTEGER NOT NULL
            );

            CREATE TABLE meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """
        )

        # Insert sorted by (pinyin, tier, -weight) for optimal B-Tree locality
        sorted_entries = sorted(
            (
                (py, abbr, word, dom, tier, weight)
                for (py, word, dom), (abbr, tier, weight) in entry_store.items()
            ),
            key=lambda r: (r[0], r[4], -r[5], r[2]),
        )
        conn.executemany(
            "INSERT INTO entries (pinyin, abbr, word, domain, tier, weight) VALUES (?, ?, ?, ?, ?, ?);",
            sorted_entries,
        )

        sorted_conts = sorted(
            (
                (prev_t, next_t, next_py, next_abbr, dom, weight)
                for (prev_t, next_t, dom), (next_py, next_abbr, weight) in cont_store.items()
            ),
            key=lambda r: (r[0], -r[5], r[1]),
        )
        conn.executemany(
            "INSERT INTO continuations (prev_text, next_text, next_pinyin, next_abbr, domain, weight) VALUES (?, ?, ?, ?, ?, ?);",
            sorted_conts,
        )

        meta_rows = [
            ("schema_version", "1"),
            ("count_china_places", str(len(words_by_domain[DOMAIN_CHINA_PLACES]))),
            ("count_idioms", str(len(words_by_domain[DOMAIN_IDIOMS]))),
            ("count_classical", str(len(words_by_domain[DOMAIN_CLASSICAL]))),
            ("count_poetry", str(len(words_by_domain[DOMAIN_POETRY]))),
            ("count_continuations", str(total_conts)),
            ("count_total", str(sum(len(v) for v in words_by_domain.values()))),
        ]
        conn.executemany("INSERT INTO meta (key, value) VALUES (?, ?);", meta_rows)

        print("[5/6] Building covering indexes and compacting with VACUUM + ANALYZE ...")
        conn.executescript(
            """
            CREATE INDEX idx_entries_pinyin ON entries(pinyin, tier, weight DESC);
            CREATE INDEX idx_entries_abbr ON entries(abbr, tier, weight DESC) WHERE abbr != '';
            CREATE INDEX idx_cont_prev ON continuations(prev_text, weight DESC);
            ANALYZE;
            VACUUM;
            """
        )
        conn.commit()
    finally:
        conn.close()

    os.replace(tmp_db, output_db)
    size_mb = output_db.stat().st_size / (1024 * 1024)
    print(f"[6/6] Wrote {output_db} ({size_mb:.2f} MB)")

    license_text = """AetherKey Extended Offline Lexicon - Open Source Data Attributions
=================================================================

The compiled offline dictionary `Resources/extended_lexicon.sqlite` incorporates
cleaned and re-indexed subsets of the following open-source datasets:

1. Administrative-divisions-of-China (China provinces, cities, counties/districts,
   townships/streets, and HK/MO/TW administrative divisions)
   - Source: https://github.com/modood/Administrative-divisions-of-China
   - License: MIT License

2. chinese-xinhua (Chinese idioms and authoritative pinyin readings)
   - Source: https://github.com/pwxcoo/chinese-xinhua
   - License: MIT License

3. chinese-poetry (Classical Chinese canons, GuWenGuanZhi, Tang/Song/Yuan poetry,
   Shijing, Chuci, and classic literary anthologies)
   - Source: https://github.com/chinese-poetry/chinese-poetry
   - License: MIT License

4. THUOCL (Tsinghua Open Chinese Lexicon - idiom and poem frequency reference)
   - Source: https://github.com/thunlp/THUOCL
   - Attribution: Natural Language Processing Lab at Tsinghua University (THUNLP)
"""
    output_licenses.write_text(license_text, encoding="utf-8")
    print(f"Wrote {output_licenses}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Build AetherKey extended offline SQLite lexicon.")
    parser.add_argument(
        "--corpus-dir",
        type=Path,
        required=True,
        help="Directory containing downloaded open-source corpora.",
    )
    parser.add_argument("--output", type=Path, default=OUTPUT_DB)
    parser.add_argument("--licenses", type=Path, default=OUTPUT_LICENSES)
    args = parser.parse_args()
    build_database(args.corpus_dir, args.output, args.licenses)


if __name__ == "__main__":
    main()
