/*
 * Library to locate, download, unpack and install a given WAD file.
 *
 * Written by Hippocrates Sendoukas, Athens, Greece, June 2003
 *
 * Copyright (C) 2003-2023 Hippocrates Sendoukas.
 *
 * This software is provided 'as-is', without any express or implied
 * warranty.  In no event will the author be held liable for any damages
 * arising from the use of this software.
 *
 * Permission is granted to anyone to use this software for any purpose,
 * including commercial applications, and to alter it and redistribute it
 * freely, subject to the following restrictions:
 *
 * * The origin of this software must not be misrepresented; you must not
 *   claim that you wrote the original software. If you use this software
 *   in a product, an acknowledgment in the product documentation would be
 *   appreciated but is not required.
 *
 * * Altered source versions must be plainly marked as such, and must not be
 *   misrepresented as being the original software.
 *
 * * This notice may not be removed or altered from any source distribution.
 */
#if _WIN32
	#define WIN32_LEAN_AND_MEAN
	#include <windows.h>
	#include <windowsx.h>
	#include <commctrl.h>
	#include <shellapi.h>
	#include <shlobj.h>
	#include <process.h>
	#include <wininet.h>
	#include <shlwapi.h>
	#include <io.h>
	#include "getwadrc.h"
	#define PATH_SEP    '\\'
	#define EOL         "\r\n"
	#define READBIN     "rb"
	#define WRITEBIN    "wb"
	static  char        *progname = "GetWAD";
	static  BOOL        dont_wait_upon_success;
	static  const char  *g_ini_name = ".\\getwad.ini";
	static  HINSTANCE   hinst;
	#define strdup(s)   _strdup(s)
	#define mktemp(s)   _mktemp(s)
	#define temp_remove(path) remove(path)
//	#include "dbgprintf.c"
#else
	#include <stdlib.h>
	#include <ctype.h>
	#include <dirent.h>
	#include <errno.h>
	#include <signal.h>
	#include <sys/file.h>
	#define BOOL        int
	#define TRUE        (1)
	#define FALSE       (0)
	#define MAX_PATH    (256)
	#define HWND        int
	#define PATH_SEP    '/'
	#define EOL         "\n"
	#define READBIN     "r"
	#define WRITEBIN    "w"
	#define SendMessage(hwnd,msg,wp,lp)
	#define PostMessage(hwnd,msg,wp,lp)
	#define lstrcmpi(a,b)  strcasecmp((a),(b))
	/*
	 * Upstream hardcodes /usr/local/etc/getwad.ini. A normal user cannot write
	 * that file, and a path taken from $HOME at build time points at the wrong
	 * home when the binary is built for a release. The file that ships with
	 * this build is getwad.ini beside the executable. g_ini_buf is filled
	 * before the first read.
	 */
	static char             g_ini_buf[MAX_PATH+1];
	static const char      *g_ini_name = g_ini_buf;
	/* Per destination, under an exclusive lock. The signal handler uses only
	 * stable paths and async-signal-safe operations. */
	#define TEMP_SLOTS 16
	static char g_temp_dir[MAX_PATH+40];
	static volatile sig_atomic_t g_temp_dir_active;
	static char g_temp_paths[TEMP_SLOTS][MAX_PATH+56];
	static volatile sig_atomic_t g_temp_active[TEMP_SLOTS];
	static int g_temp_lock = -1;
	static void temp_remove(const char *path);
#endif
#include <sys/types.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <stdint.h>
#include <ctype.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "getwad.h"
#include "inet.h"
#include "unzip.h"
#include "misc.h"
#define MAX_WADNAME     63
#define MAX_PREDEF      100
/* No legacy FTP read watchdog. HTTP and range requests enforce inactivity
   limits in inet.c rather than an overall transfer deadline. */
#define TRANSFER_LIMIT  0
#define MAX_HREFS       8191
#define MAX_HREF_SIZE   1023
#define IS_HTTP_URL(u)  (!memcmp(u,"http://",7))
#define IS_HTTPS_URL(u) (!memcmp(u,"https://",8))
#define IS_FTP_URL(u)   (!memcmp(u,"ftp://",6))
#define countof(x)      ( sizeof(x) / sizeof((x)[0]) )

static char         target_wadname[MAX_WADNAME+1];
static char         target_zipname[MAX_WADNAME+1];
static char         target_txtname[MAX_WADNAME+1];
static char         target_pk3name[MAX_WADNAME+1];
static char         target_pk7name[MAX_WADNAME+1];
static char         target_dehname[MAX_WADNAME+1];
static char         target_bexname[MAX_WADNAME+1];
static char         target_basename[MAX_WADNAME+1];
static BOOL         use_google;
static BOOL         enable_ftp;
static int          npredef;
static char         *predef[MAX_PREDEF];
static int          nextras;
static char         *extras[MAX_PREDEF];
static char         wad_dir[MAX_PATH+1];

typedef enum
{
	REQ_UNSPECIFIED,
	REQ_WAD,
	REQ_PK3,
	REQ_PK7,
	REQ_DEH,
	REQ_BEX,
	REQ_ZIP,

	REQ_TYPECOUNT
} req_type;
static  req_type    target_type;

typedef struct
{
	HWND        hdlg, hpb, hst;
	BOOL        please_stop, running, success;
	char        *pargs;
} getwad_parms;

typedef struct
{
	FILE          *f;
	int           fd;
	BOOL          first_bytes;
	getwad_parms  *gwp;
} transfer_parms;

static const char   *g_ini_section   = "Options";
static int          getwad_version   = 1;
static const char   *g_server_search = NULL;

/*
 * Default search pages for getwad 1.x OR
 * when the master search list is not available.
 */
/*
 * Used only when the master list cannot be fetched.
 * rarefiles.com was removed here: the domain was sold and no longer serves wads.
 * monkey.zdaemon.org is not in the published master list. It is kept as an
 * extra page and written back after a master refresh.
 */
static char *suggested[] = {
	"https://downloads.zdaemon.org/wads/",
	"https://duinj.af-domains.net/?RCMD=WBROWSE",
	"https://duinj.af-domains.net/?RCMD=DBROWSE&drc=tns/tns_wads",
	"https://lap.zdaemon.org/",
	"https://monkey.zdaemon.org/wads/",
	"https://www.doomworld.com/idgames/api/api.php?action=search&type=filename&out=html&query=%s",
	"https://iddqd.ru/levels?file=%s",
	"https://doom.dogsoft.net/getwad.php?search=%s",
	NULL };

static char *master_pages[] = {
	"https://getwad.zdaemon.org/master/",
	"https://zdaemon.org/getwad/",
	NULL };

/* %s is replaced with the file name. Empty until read_params fills it from
   google_url. The built-in line is used when the ini does not name one. */
static char google_url[MAX_HREF_SIZE+1];
static const char *google_url_default =
	"https://www.google.com/search?q=%s&gbv=1";


static const char *short_name(const char *url)
{
	const char  *p,*q;

	if (IS_HTTP_URL(url))
		p = url+7;
	else if (IS_HTTPS_URL(url))
		p = url+8;
	else if (IS_FTP_URL(url))
		p = url+6;
	else
		return url;
	if ( (q=strchr(p,'/')) != NULL )
		p = q+1;
	return p;
}

static void lowercase_copy(char *dest, const char *src, int destsz)
{
	int i;
	for (i=0; src[i] && i<destsz-1; i++)
		dest[i] = (char) tolower((unsigned char) src[i]);
	dest[i] = '\0';
}

static char *make_outname(const char *dirname, const char *fname)
{
	int n;
	static char temp[2*MAX_PATH+2];
	char leaf[MAX_PATH+1];

	/* Local change (not upstream 2.9): installed names are lowercase so
	   Doom's case-sensitive Linux lookups match the files on disk. */
	lowercase_copy(leaf, fname, sizeof(leaf));
	strcpy(temp,dirname);
	n = (int) strlen(temp);
	if (temp[n-1]!='\\' && temp[n-1]!='/')
		temp[n++] = PATH_SEP;
	strcpy(temp+n,leaf);
	return temp;
}

static void strcpymax(char *dest,const char *src,int destsz)
{
	int n;

	n = (int) strlen(src);
	if (n>=destsz)
		n = destsz-1;
	memcpy(dest,src,n);
	dest[n] = '\0';
}

/*
 * getwad.ini lives next to this executable. argv[0] is enough when the manager
 * runs the binary by its full path. A bare name falls back to /proc/self/exe.
 */
void getwad_ini_beside_binary(const char *argv0)
{
	char  self[MAX_PATH+1];
	char  *slash;
	int   n;

	self[0] = '\0';
	if (argv0 && argv0[0])
		strcpymax(self, argv0, sizeof(self));
	if (!strchr(self, '/'))
	{
		n = (int) readlink("/proc/self/exe", self, sizeof(self)-1);
		if (n > 0)
			self[n] = '\0';
		else
			self[0] = '\0';
	}
	slash = strrchr(self, '/');
	if (!slash)
	{
		strcpymax(g_ini_buf, "getwad.ini", sizeof(g_ini_buf));
		return;
	}
	slash[1] = '\0';
	strcpymax(g_ini_buf, self, sizeof(g_ini_buf));
	n = (int) strlen(g_ini_buf);
	strcpymax(g_ini_buf+n, "getwad.ini", sizeof(g_ini_buf)-n);
}

#if _WIN32

static BOOL get_reg_keyval(HKEY hk0,const char *branch,const char *key,char *buf,int bufsize)
{
	HKEY    hk;
	LONG    res;
	DWORD   sz;

	memset(buf,0,bufsize);
	if (RegOpenKeyEx(hk0,branch,0,KEY_QUERY_VALUE,&hk)!=ERROR_SUCCESS)
		return FALSE;

	sz = bufsize-1;
	res = RegQueryValueEx(hk,key,NULL,NULL,(unsigned char *) buf,&sz);
	RegCloseKey(hk);
	return (buf[0]!='\0');
}

#else

#define get_reg_keyval(hk0,brach,key,buf,bufsz)  (0)

static void GetPrivateProfileString(const char *section, const char *key, const char *defval,
                                    char *retbuf, int bufsz, const char *ininame)
{
	FILE    *f;
	int     n;
	char    c,*p, buf[1024], secname[256];

	strcpy(retbuf,defval);
	sprintf(secname,"[%s]\n",section);
	if ( (f=fopen(ininame,"r")) == NULL )
		return;
	n = strlen(key);
	while (fgets(buf,sizeof(buf)-1,f))
	{
		if (!lstrcmpi(buf,secname))
		{
			while (fgets(buf,sizeof(buf)-1,f))
			{
				if (buf[0]=='[')
					break;
				c = buf[n];
				buf[n] = '\0';
				if (lstrcmpi(buf,key)==0 && c=='=')
				{
					p = buf+n+1;
					n = strlen(p);
					if (n>0 && p[n-1]=='\n')
						p[n-1] = '\0';
					strcpymax(retbuf,p,bufsz);
					break;
				}
			}
			break;
		}
	}
	fclose(f);
}

static int GetPrivateProfileInt(const char *section,const char *key,int defval,const char *ininame)
{
	int   v;
	char  jnk[64];

	GetPrivateProfileString(section,key,"",jnk,sizeof(jnk),ininame);
	return (sscanf(jnk,"%d",&v)==1) ? v : defval;
}

static void strdel(char *s,int pos,int len)
{
	int k,m;

	if (pos>=0  &&  pos<(k=strlen(s)))
	{
		if ((m=pos+len)>=k)
			s[pos] = '\0';
		else
			memcpy(s+pos,s+m,k-m+1);
	}
}

static void clean_up_relative_paths(char *urlname)
{
	char *p,*q;

	while ( (p=strstr(urlname,"/../")) != NULL )
	{
		for (q=p-1; q>urlname && *q!='/'; q--)
			;
		if (*q != '/')
			break;         // hopelessly bad input
		strdel(q,0, (int)(p-q) + 3);
	}
}

static void AnsiLower(char *s)
{
	unsigned char *p;

	for (p = (unsigned char *)s;  *p;  p++)
	{
		if (isupper(*p))
			*p = tolower(*p);
	}
}

#endif

static BOOL is_valid_directory(const char *dirname)
{
	struct stat stbuf;

	return (stat(dirname, &stbuf)==0  &&  (stbuf.st_mode & S_IFDIR)!=0);
}

static void combine_url(const char *base_url,const char *rel_url,char *outbuf,unsigned bufsz)
{
#if _WIN32
	memset(outbuf,0,bufsz);
	InternetCombineUrl(base_url, rel_url, outbuf, (unsigned long *)&bufsz, ICU_NO_ENCODE);
#else
	int   n;
	char  *p;

	/* "./file.zip" is the same file as "file.zip". Leaving the dot makes the
	   joined URL end in "/./file.zip", which is not a match for "file.zip". */
	if (rel_url[0]=='.' && rel_url[1]=='/')
		rel_url += 2;
	strcpymax(outbuf,rel_url,bufsz);
	if (IS_HTTP_URL(rel_url) || IS_HTTPS_URL(rel_url) || IS_FTP_URL(rel_url))
		return;
	if (*rel_url=='/')  // absolute path in relative url
	{
		if (IS_HTTP_URL(base_url))
		{
			if ( (p=strchr(base_url+7,'/')) == NULL )
				return;
			n = (int)(p-base_url);
			if (n>=bufsz)
				return;
			memcpy(outbuf,base_url,n);
			strcpymax(outbuf+n,rel_url,bufsz-n);
		}
		else if (IS_HTTPS_URL(base_url))
		{
			if ( (p=strchr(base_url+8,'/')) == NULL )
				return;
			n = (int)(p-base_url);
			if (n>=bufsz)
				return;
			memcpy(outbuf,base_url,n);
			strcpymax(outbuf+n,rel_url,bufsz-n);
		}
		else if (IS_FTP_URL(base_url))
		{
			if ( (p=strchr(base_url+6,'/')) == NULL )
				return;
			n = (int)(p-base_url);
			if (n>=bufsz)
				return;
			memcpy(outbuf,base_url,n);
			strcpymax(outbuf+n,rel_url,bufsz-n);
		}
	}
	else		// relative path
	{
		if (IS_HTTP_URL(base_url))
		{
			if ( (p=strrchr(base_url+7,'/')) == NULL )
				return;
			n = 1 + (int)(p-base_url);
			if (n>=bufsz)
				return;
			memcpy(outbuf,base_url,n);
			strcpymax(outbuf+n,rel_url,bufsz-n);
			clean_up_relative_paths(outbuf);
		}
		else if (IS_HTTPS_URL(base_url))
		{
			if ( (p=strrchr(base_url+8,'/')) == NULL )
				return;
			n = 1 + (int)(p-base_url);
			if (n>=bufsz)
				return;
			memcpy(outbuf,base_url,n);
			strcpymax(outbuf+n,rel_url,bufsz-n);
			clean_up_relative_paths(outbuf);
		}
		else if (IS_FTP_URL(base_url))
		{
			if ( (p=strrchr(base_url+6,'/')) == NULL )
				return;
			n = 1 + (int)(p-base_url);
			if (n>=bufsz)
				return;
			memcpy(outbuf,base_url,n);
			strcpymax(outbuf+n,rel_url,bufsz-n);
			clean_up_relative_paths(outbuf);
		}
	}
#endif
}

static BOOL url_ok(const char *s)
{
	BOOL           first_time;
	unsigned char  c;

	if (!IS_HTTP_URL(s) && !IS_HTTPS_URL(s) && !IS_FTP_URL(s))
		return FALSE;
	first_time = TRUE;
	while (*s)
	{
		c = (unsigned char) *s++;
		if (c<=' ' || c>=127)
			return FALSE;
		if (c != '%')
			continue;
		c = (unsigned char) *s++;
		if (c == '%')
			continue;
		if (c != 's')
			return FALSE;
		if (first_time)
			first_time = FALSE;
		else
			return FALSE;
	}
	return TRUE;
}

static BOOL add_check(const char *url)
{
	int i;

	if (!url || !url_ok(url))
		return FALSE;
	if (npredef>=MAX_PREDEF)
		return FALSE;
	for (i=0; i<npredef; i++)
	{
		if (!strcmp(predef[i],url))
			return TRUE;
	}
	if ( (predef[npredef]=strdup(url)) == NULL )
		return FALSE;
	npredef++;
	return TRUE;
}

static BOOL add_check2(const char *url)
{
	int i;

	if (!url || !url_ok(url))
		return FALSE;
	if (nextras>=MAX_PREDEF)
		return FALSE;
	for (i=0; i<nextras; i++)
	{
		if (!strcmp(extras[i],url))
			return TRUE;
	}
	if ( (extras[nextras]=strdup(url)) == NULL )
		return FALSE;
	nextras++;
	return TRUE;
}

/*
 * Names still wanted from this invocation, besides the one currently
 * searched. A zip found for one of them can hold the others. Extensions
 * come from the install_ext setting (default ".wad"). pk3 is not in it.
 */
#define MAX_WANTED 64
static char wanted_name[MAX_WANTED][MAX_WADNAME+1];
static int  wanted_installed[MAX_WANTED];
static int  wanted_count;
static char install_ext[8][8];
static int  install_ext_count;

static int read_params(const char *force_wad_dir, BOOL fetching)
{
	int   i,n;
	char  jnk[32],temp[MAX_HREF_SIZE+1];

	for (i=0; i<npredef; i++)
		free(predef[i]);
	for (i=0; i<nextras; i++)
		free(extras[i]);

	use_google = GetPrivateProfileInt(g_ini_section,"use_google",1,g_ini_name);
	{
		char extbuf[128];
		char *ep, *tok;
		GetPrivateProfileString(g_ini_section,"install_ext",".wad",extbuf,sizeof(extbuf)-1,g_ini_name);
		install_ext_count = 0;
		ep = extbuf;
		while (install_ext_count < 8 && (tok = strtok(ep, " \t,")) != NULL)
		{
			ep = NULL;
			if (tok[0] != '.')
				continue;
			strcpymax(install_ext[install_ext_count], tok, 8);
			AnsiLower(install_ext[install_ext_count]);
			install_ext_count++;
		}
		if (install_ext_count == 0)
		{
			strcpy(install_ext[0], ".wad");
			install_ext_count = 1;
		}
	}
	enable_ftp = GetPrivateProfileInt(g_ini_section,"enable_ftp",1,g_ini_name);

	npredef = nextras = 0;
	if (getwad_version==1)
	{
		n = GetPrivateProfileInt(g_ini_section,"npredef",0,g_ini_name);
		if (n<0)
			n = 0;
		for (i=0; i<n; i++)
		{
			sprintf(jnk,"predef%03d",i);
			GetPrivateProfileString(g_ini_section,jnk,"",temp,MAX_HREF_SIZE,g_ini_name);
			ltrim(temp);
			rtrim(temp);
			add_check(temp);
		}
		if (npredef==0)
		{
			for (i=0; suggested[i]; i++)
				add_check(suggested[i]);
		}
	}
	else
	{
		n = GetPrivateProfileInt(g_ini_section,"nextra",0,g_ini_name);
		if (n<0)
			n = 0;
		for (i=0; i<n; i++)
		{
			sprintf(jnk,"extra%03d",i);
			GetPrivateProfileString(g_ini_section,jnk,"",temp,MAX_HREF_SIZE,g_ini_name);
			ltrim(temp);
			rtrim(temp);
			add_check2(temp);
		}
		if (fetching)
		{
			add_check2(g_server_search);
			n = GetPrivateProfileInt(g_ini_section,"nmaster",0,g_ini_name);
			if (n<0)
				n = 0;
			for (i=0; i<n; i++)
			{
				sprintf(jnk,"master%03d",i);
				GetPrivateProfileString(g_ini_section,jnk,"",temp,MAX_HREF_SIZE,g_ini_name);
				ltrim(temp);
				rtrim(temp);
				add_check2(temp);
			}
			if (n==0)
			{
				for (i=0; suggested[i]; i++)
					add_check2(suggested[i]);
			}
		}
	}

	GetPrivateProfileString(g_ini_section,"google_url",google_url_default,google_url,MAX_HREF_SIZE,g_ini_name);
	ltrim(google_url);
	rtrim(google_url);
	if (!strstr(google_url,"%s"))
		strcpymax(google_url,google_url_default,MAX_HREF_SIZE);

	GetPrivateProfileString(g_ini_section,"wad_dir","",wad_dir,MAX_PATH-1,g_ini_name);
	ltrim(wad_dir);
	rtrim(wad_dir);
	if (wad_dir[0]=='\0')
	{
		if (get_reg_keyval(HKEY_LOCAL_MACHINE,"Software\\Internet Doom", "InstallDir",wad_dir,sizeof(wad_dir)-32))
			strcpy(wad_dir,make_outname(wad_dir,"wads"));
	}

	if (force_wad_dir && force_wad_dir[0])
		strcpymax(wad_dir,force_wad_dir,MAX_PATH);

	return (wad_dir[0]!='\0'  &&  is_valid_directory(wad_dir));
}

#if _WIN32

static void save_params(BOOL allow_dest_spec)
{
	int   i;
	char  jnk[32];

	sprintf(jnk,"%d",use_google);
	WritePrivateProfileString(g_ini_section,"use_google",jnk,g_ini_name);
	sprintf(jnk,"%d",enable_ftp);
	WritePrivateProfileString(g_ini_section,"enable_ftp",jnk,g_ini_name);

	if (allow_dest_spec)
		WritePrivateProfileString(g_ini_section,"wad_dir",wad_dir,g_ini_name);

	if (getwad_version==1)
	{
		sprintf(jnk,"%d",npredef);
		WritePrivateProfileString(g_ini_section,"npredef",jnk,g_ini_name);
		for (i=0; i<npredef; i++)
		{
			sprintf(jnk,"predef%03d",i);
			WritePrivateProfileString(g_ini_section,jnk,predef[i],g_ini_name);
		}
	}
	else
	{
		sprintf(jnk,"%d",nextras);
		WritePrivateProfileString(g_ini_section,"nextra",jnk,g_ini_name);
		for (i=0; i<nextras; i++)
		{
			sprintf(jnk,"extra%03d",i);
			WritePrivateProfileString(g_ini_section,jnk,extras[i],g_ini_name);
		}
	}
}

static int WINAPI BrowseCallbackProc(HWND hwnd,UINT msg,LPARAM lp, LPARAM pdata)
{
	TCHAR szDir[MAX_PATH];

	switch (msg)
	{
		case BFFM_INITIALIZED:
			SendMessage(hwnd,BFFM_SETSELECTION,TRUE,pdata);
			break;

		case BFFM_SELCHANGED:
			if (SHGetPathFromIDList((LPITEMIDLIST) lp ,szDir))
				SendMessage(hwnd,BFFM_SETSTATUSTEXT,0,(LPARAM)szDir);
			break;
	}
	return 0;
}

static BOOL select_directory(HWND hwnd,char *dirname)
{
	BOOL            rc;
	LPMALLOC        pMalloc;
	LPITEMIDLIST    pidl;
	BROWSEINFO      bi;

	if (SHGetMalloc(&pMalloc))
		return FALSE;
	rc = FALSE;
	memset(&bi,0,sizeof(bi));
	bi.hwndOwner  = hwnd;
	bi.lpszTitle  = "Select the directory where the WADs will be placed";
	bi.ulFlags    = BIF_RETURNONLYFSDIRS | BIF_STATUSTEXT;
	bi.lpfn       = BrowseCallbackProc;
	bi.lParam     = (LPARAM) dirname;

	if ( (pidl=SHBrowseForFolder(&bi)) != NULL )
	{
		if (SHGetPathFromIDList(pidl,dirname))
			rc = TRUE;
		#ifdef __cplusplus
			pMalloc->Free(pidl);
		#else
			pMalloc->lpVtbl->Free(pMalloc,pidl);
		#endif
	}
	#ifdef __cplusplus
		pMalloc->Release();
	#else
		pMalloc->lpVtbl->Release(pMalloc);
	#endif
	return rc;
}

static void Msg(HWND h,const char *s)
{
	if (!h)
		h = GetActiveWindow();
	MessageBox(h,s,progname,MB_ICONSTOP|MB_OK);
}

static BOOL FAR WINAPI CheckURL(HSRECORD *p)
{
	char  *s;

	rtrim(p->fld[0].buf);
	ltrim(p->fld[0].buf);
	s = p->fld[0].buf;
	if (s[0]=='\0')
	{
		MessageBeep(0);
		return FALSE;
	}
	if (!url_ok(s))
	{
		Msg(0,  "You must specify an HTTP or FTP URL! It may also "
		        "contain the %s sequence which will be replaced by "
		        "the desired WAD name (this is useful for search "
		        "engine URLs). To use a % character inside the "
		        "URL, you must specify it twice (ie., %%).");
		return FALSE;
	}
	return TRUE;
}

static void lb_update_width(HWND hlb)
{
	int     n,i,maxx;
	HDC     hdc;
	SIZE    sz;
	HFONT   hfold;
	char    buf[MAX_HREF_SIZE+1];

	if ( (hdc=GetDC(hlb)) == 0 )
		return;
	hfold = SelectFont(hdc,GetWindowFont(hlb));
	maxx = 0;
	n = ListBox_GetCount(hlb);
	for (i=0; i<n; i++)
	{
		memset(buf,0,sizeof(buf));
		ListBox_GetText(hlb,i,buf);
		memset(&sz,0,sizeof(sz));
		GetTextExtentPoint32(hdc,buf,(int)strlen(buf),&sz);
		if (sz.cx>maxx)
			maxx = sz.cx;
	}
	SelectFont(hdc,hfold);
	ReleaseDC(hlb,hdc);
	maxx += GetSystemMetrics(SM_CXVSCROLL);
	ListBox_SetHorizontalExtent(hlb,maxx);
}

static void add_edit_predef(HWND hdlg,HWND hlb,int i)
{
	HSRECORD    r;
	BOOL        is_new;
	char        temp[MAX_HREF_SIZE+1];

	is_new = (i<0);
	memset(temp,0,sizeof(temp));
	if (!is_new)
		ListBox_GetText(hlb,i,temp);

	memset(&r,0,sizeof(r));
	r.hwnd           = hdlg;
	r.caption        = "URL of Search Page";
	r.oklabel        = "OK";
	r.canlabel       = "Cancel";
	r.valfun         = (valfun_ptr) CheckURL;
	r.nfields        = 1;
	r.fld[0].label   = "";
	r.fld[0].buf     = temp;
	r.fld[0].size    = MAX_HREF_SIZE;
	r.fld[0].enabled = 1;
	if (!edit_record(hinst,"dlg1",&r))
		return;
	ltrim(temp);
	rtrim(temp);
	if (temp[0]=='\0')
	{
		MessageBeep(0);
		return;
	}
	if (is_new)
	{
		ListBox_AddString(hlb,temp);
		i = ListBox_GetCount(hlb)-1;
	}
	else
	{
		ListBox_DeleteString(hlb,i);
		ListBox_InsertString(hlb,i,temp);
	}
	ListBox_SetCurSel(hlb,i);
	lb_update_width(hlb);
}

INT_PTR CALLBACK OptProc(HWND hdlg, UINT msg, WPARAM wparam, LPARAM lparam)
{
	HANDLE      hbmp;
	HWND        h;
	int         i,n,k;
	char        temp[MAX_HREF_SIZE+1],temp_dir[MAX_PATH+1];
	static BOOL allow_dest_spec;

	switch(msg)
	{
		case WM_INITDIALOG:
			allow_dest_spec = (BOOL) lparam;
			center_window(hdlg);
			read_params(NULL,FALSE);
			hbmp = LoadImage(hinst,"add_img",IMAGE_BITMAP,0,0,LR_LOADMAP3DCOLORS);
			SendMessage(GetDlgItem(hdlg,IDD_ADD),BM_SETIMAGE,IMAGE_BITMAP,(LPARAM)hbmp);

			hbmp = LoadImage(hinst,"del_img",IMAGE_BITMAP,0,0,LR_LOADMAP3DCOLORS);
			SendMessage(GetDlgItem(hdlg,IDD_DEL),BM_SETIMAGE,IMAGE_BITMAP,(LPARAM)hbmp);

			hbmp = LoadImage(hinst,"prop_img",IMAGE_BITMAP,0,0,LR_LOADMAP3DCOLORS);
			SendMessage(GetDlgItem(hdlg,IDD_EDIT),BM_SETIMAGE,IMAGE_BITMAP,(LPARAM)hbmp);

			hbmp = LoadImage(hinst,"up_img",IMAGE_BITMAP,0,0,LR_LOADMAP3DCOLORS);
			SendMessage(GetDlgItem(hdlg,IDD_UP),BM_SETIMAGE,IMAGE_BITMAP,(LPARAM)hbmp);

			hbmp = LoadImage(hinst,"down_img",IMAGE_BITMAP,0,0,LR_LOADMAP3DCOLORS);
			SendMessage(GetDlgItem(hdlg,IDD_DOWN),BM_SETIMAGE,IMAGE_BITMAP,(LPARAM)hbmp);

			if (allow_dest_spec)
			{
				hbmp = LoadImage(hinst,"browse_img",IMAGE_BITMAP,0,0,LR_LOADMAP3DCOLORS);
				SendMessage(GetDlgItem(hdlg,IDD_DIRBR),BM_SETIMAGE,IMAGE_BITMAP,(LPARAM)hbmp);
				h = GetDlgItem(hdlg,IDD_WADDIR);
				Edit_SetText(h,wad_dir);
				Edit_LimitText(h,MAX_PATH-1);
			}
			else
			{
				ShowWindow(GetDlgItem(hdlg,IDD_DESTLBL),SW_HIDE);
				ShowWindow(GetDlgItem(hdlg,IDD_WADDIR),SW_HIDE);
				ShowWindow(GetDlgItem(hdlg,IDD_DIRBR),SW_HIDE);
			}

			h = GetDlgItem(hdlg,IDD_USEGOOGLE);
			Button_SetCheck(h,use_google);

			h = GetDlgItem(hdlg,IDD_ENABLEFTP);
			Button_SetCheck(h,enable_ftp);

			h = GetDlgItem(hdlg,IDD_PREDEF);
			if (getwad_version==1)
			{
				for (i=0; i<npredef; i++)
					ListBox_AddString(h,predef[i]);
			}
			else
			{
				for (i=0; i<nextras; i++)
					ListBox_AddString(h,extras[i]);
				SetDlgItemText(hdlg,IDD_LBLABEL,"Extra search pages:");
			}
			if (ListBox_GetCount(h)>0)
				ListBox_SetCurSel(h,0);
			lb_update_width(h);
			return TRUE;

		case WM_COMMAND:
			switch (GET_WM_COMMAND_ID(wparam,lparam))
			{
				case IDD_ADD:
					h = GetDlgItem(hdlg,IDD_PREDEF);
					if (ListBox_GetCount(h)>=MAX_PREDEF)
					{
						MessageBox(hdlg,"You cannot add any more search pages",progname,MB_ICONSTOP);
						return TRUE;
					}
					add_edit_predef(hdlg,h,-1);
					return TRUE;

				case IDD_PREDEF:
					if (GET_WM_COMMAND_CMD(wparam,lparam)!=LBN_DBLCLK)
						break;
					// Fall-through

				case IDD_EDIT:
					h = GetDlgItem(hdlg,IDD_PREDEF);
					i = ListBox_GetCurSel(h);
					if (i>=0 && i<ListBox_GetCount(h))
						add_edit_predef(hdlg,h,i);
					return TRUE;

				case IDD_UP:
					h = GetDlgItem(hdlg,IDD_PREDEF);
					i = ListBox_GetCurSel(h);
					n = ListBox_GetCount(h);
					if (i<=0 || i>=n)
					{
						MessageBeep(0);
						return TRUE;
					}
					ListBox_GetText(h,i,temp);
					ListBox_DeleteString(h,i);
					ListBox_InsertString(h,i-1,temp);
					ListBox_SetCurSel(h,i-1);
					return TRUE;

				case IDD_DOWN:
					h = GetDlgItem(hdlg,IDD_PREDEF);
					i = ListBox_GetCurSel(h);
					n = ListBox_GetCount(h);
					if (i<0 || i>=n-1)
					{
						MessageBeep(0);
						return TRUE;
					}
					ListBox_GetText(h,i,temp);
					ListBox_DeleteString(h,i);
					ListBox_InsertString(h,i+1,temp);
					ListBox_SetCurSel(h,i+1);
					return TRUE;

				case IDD_DEL:
					h = GetDlgItem(hdlg,IDD_PREDEF);
					i = ListBox_GetCurSel(h);
					if (i<0 || i>=ListBox_GetCount(h))
						MessageBeep(0);
					else if (MessageBox(hdlg,"Are you sure you want to delete this item?",progname,MB_ICONQUESTION|MB_YESNO|MB_DEFBUTTON2)==IDYES)
					{
						ListBox_DeleteString(h,i);
						lb_update_width(h);
					}
					return TRUE;

				case IDD_DIRBR:
					if (select_directory(hdlg,temp_dir))
						Edit_SetText(GetDlgItem(hdlg,IDD_WADDIR),temp_dir);
					return TRUE;

				case IDOK:
					if (allow_dest_spec)
					{
						Edit_GetText(GetDlgItem(hdlg,IDD_WADDIR),temp_dir,MAX_PATH-1);
						ltrim(temp_dir);
						rtrim(temp_dir);
						if (temp_dir[0]=='\0')
						{
							Msg(hdlg,"You have to specify the WAD directory!");
							return TRUE;
						}
						strcpy(wad_dir,temp_dir);
					}
					use_google = Button_GetCheck(GetDlgItem(hdlg,IDD_USEGOOGLE));
					enable_ftp = Button_GetCheck(GetDlgItem(hdlg,IDD_ENABLEFTP));
					if (getwad_version==1)
					{
						for (i=0; i<npredef; i++)
							free(predef[i]);
					}
					else
					{
						for (i=0; i<nextras; i++)
							free(extras[i]);
					}

					h = GetDlgItem(hdlg,IDD_PREDEF);
					n = ListBox_GetCount(h);
					k = 0;
					for (i=0; i<n; i++)
					{
						ListBox_GetText(h,i,temp);
						if (temp[0]=='\0')
							break;
						if (k>=MAX_PREDEF)
							break;
						if (getwad_version==1)
						{
							if ( (predef[k]=strdup(temp)) == NULL )
								break;
						}
						else
						{
							if ( (extras[k]=strdup(temp)) == NULL )
								break;
						}
						k++;
					}
					if (getwad_version==1)	npredef = k;
					else			nextras = k;
					save_params(allow_dest_spec);
					EndDialog(hdlg,TRUE);
					return TRUE;

				case IDCANCEL:
					EndDialog(hdlg,TRUE);
					return TRUE;

				case IDD_REVERT:
					if (MessageBox(hdlg,"Are you sure you want to reset the options to their default values?",
						progname,MB_ICONQUESTION|MB_YESNO|MB_DEFBUTTON2)!=IDYES)
					return TRUE;

					Button_SetCheck(GetDlgItem(hdlg,IDD_USEGOOGLE),TRUE);
					Button_SetCheck(GetDlgItem(hdlg,IDD_ENABLEFTP),TRUE);

					h = GetDlgItem(hdlg,IDD_PREDEF);
					ListBox_ResetContent(h);
					if (getwad_version==1)
					{
						for (i=0;  suggested[i];  i++)
							ListBox_AddString(h,suggested[i]);
						ListBox_SetCurSel(h,0);
					}
					lb_update_width(h);
					return TRUE;
			}
			break;
	}
	return FALSE;
}

void WINAPI getwad_setup(HWND hwnd, BOOL allow_dest_spec, LPCSTR ini_name, LPCSTR ini_sec)
{
	if (ini_name && *ini_name)
		g_ini_name = ini_name;
	if (ini_sec  && *ini_sec )
		g_ini_section = ini_sec;
	getwad_version = 1;
	DialogBoxParam(hinst, "OPTS", hwnd, OptProc, allow_dest_spec);
}

void WINAPI getwad2_setup(HWND hwnd, BOOL allow_dest_spec, LPCSTR ini_name, LPCSTR ini_sec)
{
	if (ini_name && *ini_name)
		g_ini_name = ini_name;
	if (ini_sec  && *ini_sec )
		g_ini_section = ini_sec;
	getwad_version = 2;
	DialogBoxParam(hinst, "OPTS", hwnd, OptProc, allow_dest_spec);
}

static void log_out(getwad_parms *gwp,const char *msg)
{
	int n = GetWindowTextLength(gwp->hst);
	SendMessage(gwp->hst,EM_SETSEL,n,n);
	SendMessage(gwp->hst,EM_REPLACESEL,FALSE,(LPARAM)msg);
}

#else

/* Line buffered. A full buffer would hide every line until the search ends,
   and the manager would have nothing to show while a wad is downloading. */
#define log_out(a,b)    do { fputs((b),stdout); fflush(stdout); } while (0)

#endif

static BOOL zip_extract(const char *zipname, const char *fname_in_zip,
		const char *fname_extracted, int case_sensitive, int discard_path, char **s);
static char *new_tempfile(void);

static BOOL zip_extract_to(const char *zipname, const char *fname_in_zip,
		const char *fname_extracted, int case_sensitive, int discard_path, char **s)
{
	unzFile     uzf;
	unz_file_info member;
	FILE        *fout;
	int         n;
	uint64_t    written = 0;
	char        buf[2048];
	static char errstr[512+2*MAX_PATH];

	*s = NULL;
	if ( (uzf=unzOpen(zipname)) == NULL )
	{
		sprintf(errstr,"The downloaded file is either not a zip file or it has been corrupted");
		*s = errstr;
		return FALSE;
	}
	if (unzLocateFile(uzf,fname_in_zip, (case_sensitive) ? 1 : 2,discard_path,buf) != UNZ_OK )
	{
		unzClose(uzf);
		sprintf(errstr,"Cannot find \"%s\" in the downloaded zip file",fname_in_zip);
		*s = errstr;
		return FALSE;
	}
	if (unzGetCurrentFileInfo(uzf,&member,NULL,0,NULL,0,NULL,0) != UNZ_OK ||
	    unzOpenCurrentFile(uzf) != UNZ_OK)
	{
		unzClose(uzf);
		sprintf(errstr,"Cannot open file \"%s\" in the downloaded zip file." EOL
			"The zip file is either corrupt or uses an unsupported compression scheme.",
			fname_in_zip);
		*s = errstr;
		return FALSE;
	}
	if ( (fout=fopen(fname_extracted,WRITEBIN)) == NULL )
	{
		unzCloseCurrentFile(uzf);
		unzClose(uzf);
		sprintf(errstr,"Cannot open \"%s\" for writing",fname_extracted);
		*s = errstr;
		return FALSE;
	}
	for (;;)
	{
		n = unzReadCurrentFile(uzf,buf,sizeof(buf));
		if (n==0) break;
		if (n<0)
		{
			sprintf(errstr,
				"Cannot read file \"%s\" in the downloaded zip file." EOL
				"The zip file is probably corrupt.",
				fname_in_zip);
			DEEP_SHIT:
			*s = errstr;
			unzCloseCurrentFile(uzf);
			unzClose(uzf);
			fclose(fout);
			remove(fname_extracted);
			return FALSE;
		}
		if (fwrite(buf,n,1,fout) != 1)
		{
			sprintf(errstr,"Cannot write to \"%s\"",fname_extracted);
			goto DEEP_SHIT;
		}
		written += (unsigned)n;
	}
	if (unzCloseCurrentFile(uzf) != UNZ_OK || written != member.uncompressed_size)
	{
		unzClose(uzf);
		fclose(fout);
		remove(fname_extracted);
		sprintf(errstr,
			"Cannot read file \"%s\" in the downloaded zip file." EOL
			"The zip file is probably corrupt.",
			fname_in_zip);
		*s = errstr;
		return FALSE;
	}
	unzClose(uzf);
	if (fclose(fout) != 0)
	{
		remove(fname_extracted);
		*s = "Cannot finish writing extracted file" EOL;
		return FALSE;
	}
	#if !_WIN32
		chmod(fname_extracted,S_IRUSR|S_IWUSR|S_IRGRP|S_IROTH);
	#endif
	return TRUE;
}

static void set_default_install_ext(void)
{
	strcpy(install_ext[0], ".wad");
	install_ext_count = 1;
}

static int extension_allowed(const char *leaf)
{
	int i, n, e;
	n = (int) strlen(leaf);
	for (i=0; i<install_ext_count; i++)
	{
		e = (int) strlen(install_ext[i]);
		if (e>0 && n>=e && !lstrcmpi(leaf+n-e, install_ext[i]))
			return 1;
	}
	return 0;
}

static void remember_wanted(const char *args)
{
	char *copy, *p, *name;
	int i;

	wanted_count = 0;
	memset(wanted_installed, 0, sizeof(wanted_installed));
	if (!args || !*args)
		return;
	if ( (copy=strdup(args)) == NULL )
		return;
	p = copy;
	while (wanted_count < MAX_WANTED && (p=get_arg(p,&name)) && name && *name)
	{
		for (i=0; i<wanted_count; i++)
			if (!lstrcmpi(wanted_name[i], name))
				break;
		if (i==wanted_count && extension_allowed(name))
		{
			strcpymax(wanted_name[wanted_count], name, MAX_WADNAME);
			AnsiLower(wanted_name[wanted_count]);
			wanted_count++;
		}
	}
	free(copy);
}

static int wanted_index(const char *leaf)
{
	int i;
	const char *base = leaf;
	for (i=0; leaf[i]; i++)
		if (leaf[i]=='/' || leaf[i]=='\\')
			base = leaf+i+1;
	for (i=0; i<wanted_count; i++)
		if (!wanted_installed[i] && !lstrcmpi(wanted_name[i], base))
			return i;
	return -1;
}

static int installed_index(const char *name)
{
	int i;
	for (i=0; i<wanted_count; i++)
		if (wanted_installed[i] && !lstrcmpi(wanted_name[i], name))
			return i;
	return -1;
}

/*
 * Read the zip directory. Install every member whose leaf is still in the
 * wanted list and whose extension is allowed. One download then covers
 * btsx_e1.zip holding both btsx_e1a.wad and btsx_e1b.wad. A pk3 member is
 * skipped. Returns how many members were installed.
 */
static int install_wanted_from_zip(getwad_parms *gwp, const char *zipname)
{
	unzFile uzf;
	char    member[512];
	char    *outname, *errmsg;
	int     n = 0, idx;

	if ( (uzf=unzOpen(zipname)) == NULL )
		return 0;
	if (unzGoToFirstFile(uzf) != UNZ_OK)
	{
		unzClose(uzf);
		return 0;
	}
	do
	{
		member[0] = '\0';
		if (unzGetCurrentFileInfo(uzf,NULL,member,sizeof(member)-1,NULL,0,NULL,0) != UNZ_OK)
			continue;
		idx = wanted_index(member);
		if (idx < 0)
			continue;
		if (!extension_allowed(wanted_name[idx]))
			continue;
		outname = make_outname(wad_dir, wanted_name[idx]);
		if (!zip_extract(zipname, member, outname, 0, 1, &errmsg))
		{
			log_out(gwp, errmsg);
			log_out(gwp, EOL);
			continue;
		}
		log_out(gwp, "INSTALLED ");
		log_out(gwp, wanted_name[idx]);
		log_out(gwp, EOL);
		wanted_installed[idx] = 1;
		n++;
	} while (unzGoToNextFile(uzf) == UNZ_OK);
	unzClose(uzf);
	return n;
}

/*
 * Look at a zip link before downloading it. The central directory sits just
 * before the end-of-directory record, and that record may be followed by a
 * comment of up to 65535 bytes. A server that accepts ranges returns 206 for
 * the tail and then for the directory. A server that ignores ranges returns
 * 200 with the whole body; that is discarded and the link is left for the
 * normal search. No host name is special-cased. Returns 1 when wanted
 * members were installed.
 *
 * curl's CURLOPT_RANGE is the bare span ("-65557", "100-200"), not the HTTP
 * header value "bytes=-65557".
 */
static char *new_tempfile(void);
int WINAPI page_transfer(void *cookie, unsigned char *buf, int n);
int WINAPI transfer_reset(void *cookie);
int WINAPI page_status(void *cookie, inet_status_type ns, int ut, int ne,
                       char *host, unsigned cur_bytes, unsigned tot_bytes);

static unsigned long rd16(const unsigned char *p)
{
	return (unsigned long)p[0] | ((unsigned long)p[1] << 8);
}

static unsigned long rd32(const unsigned char *p)
{
	return (unsigned long)p[0] | ((unsigned long)p[1] << 8) |
	       ((unsigned long)p[2] << 16) | ((unsigned long)p[3] << 24);
}

/* Names stored in one central-directory blob. The blob is not a zip file,
   so the unzip reader cannot open it. Returns how many still-wanted names
   it lists. */
static int cd_blob_holds_wanted(const unsigned char *cd, unsigned long len)
{
	unsigned long i = 0;
	int n = 0;
	while (i + 46 <= len)
	{
		unsigned long namelen, extra, comment;
		char name[MAX_WADNAME+1];
		if (cd[i] != 0x50 || cd[i+1] != 0x4b || cd[i+2] != 0x01 || cd[i+3] != 0x02)
			break;
		namelen = rd16(cd+i+28);
		extra   = rd16(cd+i+30);
		comment = rd16(cd+i+32);
		if (i + 46 + namelen > len)
			break;
		if (namelen > 0 && namelen < sizeof(name))
		{
			memcpy(name, cd+i+46, namelen);
			name[namelen] = '\0';
			if (wanted_index(name) >= 0)
				n++;
		}
		i += 46 + namelen + extra + comment;
	}
	return n;
}

/* Offset of the EOCD signature inside a tail that ends at EOF.
   A comment may follow the 22-byte record, so the signature is not always
   the last 22 bytes. Returns -1 when the tail is not an end record. */
static long find_eocd(const unsigned char *tail, unsigned long len)
{
	long i;
	if (len < 22)
		return -1;
	for (i = (long)len - 22; i >= 0; i--)
	{
		unsigned long comment;
		if (tail[i] != 0x50 || tail[i+1] != 0x4b || tail[i+2] != 0x05 || tail[i+3] != 0x06)
			continue;
		comment = rd16(tail+i+20);
		if ((unsigned long)i + 22 + comment == len)
			return i;
	}
	return -1;
}

/* 1 when the zip's directory names a file still on the wanted list and
   those members were installed from one download of the archive. 0 when
   the server will not serve the directory, the directory names nothing
   still wanted, or the download did not install a member. */
static int probe_zip_directory(getwad_parms *gwp, const char *url)
{
	char *eocd_path, *cd_path, range[64];
	long  code = 0;
	unsigned char *tail = NULL;
	FILE *f;
	unsigned long cd_size, cd_off, tail_len = 0;
	long eocd_at;
	int got = 0;

	eocd_path = new_tempfile();
	if (!eocd_path)
		return 0;
	/* Suffix form. 22 bytes of record plus the longest legal comment. */
	if (!curl_fetch_range(url, "-65557", eocd_path, &code) || code != 206)
	{
		temp_remove(eocd_path);
		return 0;
	}
	f = fopen(eocd_path, "rb");
	if (!f)
	{
		temp_remove(eocd_path);
		return 0;
	}
	fseek(f, 0, SEEK_END);
	tail_len = (unsigned long)ftell(f);
	fseek(f, 0, SEEK_SET);
	if (tail_len >= 22 && tail_len <= 65557UL)
		tail = malloc(tail_len);
	if (!tail || fread(tail, 1, tail_len, f) != tail_len)
	{
		fclose(f);
		temp_remove(eocd_path);
		free(tail);
		return 0;
	}
	fclose(f);
	temp_remove(eocd_path);
	eocd_at = find_eocd(tail, tail_len);
	if (eocd_at < 0)
	{
		free(tail);
		return 0;
	}
	cd_size = rd32(tail+eocd_at+12);
	cd_off  = rd32(tail+eocd_at+16);
	free(tail);
	/* 0xffffffff is the ZIP64 marker. Ordinary wad archives do not use it. */
	if (cd_size == 0 || cd_size == 0xffffffffUL || cd_size > 2000000UL)
		return 0;
	if (cd_off == 0xffffffffUL)
		return 0;
	cd_path = new_tempfile();
	if (!cd_path)
		return 0;
	sprintf(range, "%lu-%lu", cd_off, cd_off + cd_size - 1);
	if (!curl_fetch_range(url, range, cd_path, &code) || code != 206)
	{
		temp_remove(cd_path);
		return 0;
	}
	/* The range is only the directory: names, not file bytes. A hit is one
	   download of the archive, then every still-wanted member is installed. */
	{
		unsigned char *blob;
		unsigned long blen;
		FILE *cf = fopen(cd_path, "rb");
		int holds = 0;
		if (cf)
		{
			fseek(cf, 0, SEEK_END);
			blen = (unsigned long)ftell(cf);
			fseek(cf, 0, SEEK_SET);
			blob = malloc(blen ? blen : 1);
			if (blob && fread(blob, 1, blen, cf) == blen)
				holds = cd_blob_holds_wanted(blob, blen);
			free(blob);
			fclose(cf);
		}
		if (holds > 0)
		{
			char *full;
			transfer_parms tp;
			inet_error_type iet;
			char real_url[4096];
			log_out(gwp, "CENTRAL DIRECTORY LISTS WANTED FILES" EOL);
			full = new_tempfile();
			if (full)
			{
				tp.first_bytes = TRUE;
				tp.gwp = gwp;
				tp.fd = -1;
				if ( (tp.f=fopen(full, WRITEBIN)) != NULL )
				{
					iet = inet_fetch((char *)url, page_transfer, transfer_reset, page_status, 0, 0, NULL, &tp, TRANSFER_LIMIT, real_url);
					if (fclose(tp.f) == 0 && iet == INETERR_NOERROR)
						got = install_wanted_from_zip(gwp, full) > 0;
				}
				temp_remove(full);
			}
		}
	}
	temp_remove(cd_path);
	return got;
}

int WINAPI page_transfer(void *cookie,unsigned char *buf,int n)
{
	transfer_parms *tp = (transfer_parms *) cookie;

	if (tp->gwp->please_stop)
		return 0;
	if (n <= 0)
		return 1;
	/* The body goes to the fd opened for this transfer. fwrite of the same
	   bytes left the FILE unusable on a short body, and the next read aborted. */
	if (tp->fd >= 0)
	{
		int off = 0;
		while (off < n)
		{
			ssize_t w = write(tp->fd, buf+off, (size_t)(n-off));
			if (w <= 0)
				return 0;
			off += (int)w;
		}
		return 1;
	}
	return (fwrite(buf, 1, (size_t)n, tp->f) == (size_t)n);

}

int WINAPI transfer_reset(void *cookie)
{
	transfer_parms *tp = (transfer_parms *) cookie;

	if (tp->gwp->please_stop) return 0;
	/* A redirect starts the body over. The bytes are on the fd, not in a
	   FILE buffer, so rewinding and truncating that fd is the whole reset. */
	if (tp->fd >= 0)
		return (lseek(tp->fd, 0, SEEK_SET) >= 0 && ftruncate(tp->fd, 0) == 0);
	if (tp->f)
	{
		return fflush(tp->f) == 0 && fseek(tp->f, 0, SEEK_SET) == 0 &&
		       ftruncate(fileno(tp->f), 0) == 0;
	}
	return 0;
}

int WINAPI page_status(void *cookie,inet_status_type ns, int ut, int ne,
                       char *host,unsigned cur_bytes,unsigned tot_bytes)
{
	transfer_parms  *tp;
	int             i;
	char            jnk[1024];
	static inet_error_type nea[] = {
		INETERR_BADPARMS,
		INETERR_BADURL,
		INETERR_NOCONNECT,
		INETERR_CANNOTSEND,
		INETERR_CANCELED,
		INETERR_BADRESPONSE,
		INETERR_NOLOGIN,
		INETERR_BADPATH,
		INETERR_BADFILE,
		INETERR_NODATA,
		INETERR_REDIRECTED,
		INETERR_BADREDIRECTION,
		INETERR_SHORTFILE,
		INETERR_BADZSTREAM,
		INETERR_TIMEOUT,
		INETERR_NOCURLINIT,
		INETERR_CANNOTREAD
	};
	static char *msg[] = {
		"Invalid parameters",
		"Invalid URL",
		"Cannot connect to remote host",
		"Cannot send data to remote host",
		"Canceled",
		"Invalid host responce",
		"Cannot login to remote host. Check your user ID and password",
		"The specified directory is invalid",
		"The specified file cannot be found",
		"The specified URL contains no data",
		"The specified URL has been redirected too many times",
		"The specified URL has been redirected to a non-supported protocol",
		"The connection appears to have been broken prematurely",
		"Decompression error",
		"Timeout",
		"Cannot initialize the CURL library",
		"Cannot read data from the specified URL"
	};

	tp = (transfer_parms *) cookie;
	jnk[0] = '\0';
	switch (ns)
	{
		case INETST_CONNECTING:
			sprintf(jnk,"Connecting to %s (%s)..." EOL,host,inet_url_type_str(ut));
			tp->first_bytes = TRUE;
			break;

		case INETST_AUTHENTICATING:
			sprintf(jnk,"Authenticating user..." EOL);
			tp->first_bytes = TRUE;
			break;

		case INETST_STARTING:
			//sprintf(jnk,"Starting transfer of %s..." EOL,short_name(host));
			tp->first_bytes = TRUE;
			break;

		case INETST_PREPARING:
			//sprintf(jnk,"Preparing transfer of %s..." EOL,short_name(host));
			tp->first_bytes = TRUE;
			break;

		case INETST_REDIRECTING:
			sprintf(jnk,"Redirecting to %s (%s)..." EOL,host,inet_url_type_str(ut));
			tp->first_bytes = TRUE;
			break;

		case INETST_TRANSFERRING:
			#ifndef _WIN32
			/* Once a second, with the bytes so far. The first line alone left
			   a long download looking idle. */
			{
				static time_t last_progress;
				time_t now = time(NULL);
				long got = cur_bytes;
				/* The callback often reports 0 until the server sends a size.
				   The file already holds the bytes. */
				if (got<=0 && tp->f)
				{
					long pos = ftell(tp->f);
					if (pos>0)
						got = pos;
				}
				if (tp->first_bytes || (got>0 && now != last_progress))
				{
					if (tot_bytes>0)
						sprintf(jnk,"Transferring %s (%s of %s) ..." EOL,
							short_name(host), fmt_size(got), fmt_size(tot_bytes));
					else if (got>0)
						sprintf(jnk,"Transferring %s (%s) ..." EOL,
							short_name(host), fmt_size(got));
					else
						sprintf(jnk,"Transferring %s ..." EOL,short_name(host));
					last_progress = now;
					tp->first_bytes = FALSE;
				}
			}
			#else
			if (tp->first_bytes)
			{
				if (tot_bytes>0)
					sprintf(jnk,"Transferring %s (%s) ..." EOL,short_name(host),fmt_size(tot_bytes));
				else
					sprintf(jnk,"Transferring %s ..." EOL,short_name(host));
				tp->first_bytes = FALSE;
			}
			#endif
			#if _WIN32
			{
				int n;

				if (tot_bytes>0)
				{
					n = MulDiv(cur_bytes,100,tot_bytes);
					if (n<0)
						n = 0;
					if (n>100) n = 100;
				}
				else
				{
					n = (int) SendMessage(tp->gwp->hpb,PBM_GETPOS,0,0) + 5;
					if (n>100)
						n = 0;
				}
				SendMessage(tp->gwp->hpb,PBM_SETPOS,n,0);
			}
			#endif
			break;

		case INETST_FINISHED:
			if (ne==INETERR_NOERROR)
			{
				sprintf(jnk,"Finished" EOL EOL);
				SendMessage(tp->gwp->hpb,PBM_SETPOS,100,0);
			}
			else
			{
				for (i=countof(nea)-1; i>=0; i--)
				{
					if (ne==nea[i])
						break;
				}
				if (i>=0)
					sprintf(jnk,"ERROR: %s" EOL EOL,msg[i]);
				else
					sprintf(jnk,"ERROR: invalid net error (%d)" EOL EOL,(int)ne);
			}
			break;

		default:
			sprintf(jnk,"INTERNAL ERROR: invalid net status (%d)" EOL EOL,(int)ns);
	}
	if (jnk[0])
		log_out(tp->gwp,jnk);
	return (tp->gwp->please_stop) ? 0 : 1;
}

static char *new_tempfile(void)
{
	static char temp[MAX_PATH+1];
	#if _WIN32
		int n;

		memset(temp,0,sizeof(temp));
		if (GetTempPath(MAX_PATH-32,temp)==0)
			GetWindowsDirectory(temp,MAX_PATH-32);
		if (temp[0]=='\0')
			strcpy(temp,"c:\\");
		n = (int) strlen(temp);
		if (temp[n-1]!='\\' && temp[n-1]!='/')
			temp[n++] = '\\';
		strcpy(temp+n,"gwXXXXXX");
		/* _mktemp only picks a name. The caller creates the file. */
		if (mktemp(temp) == NULL || temp[0] == '\0')
			return NULL;
	#else
		int fd, i;
		char *path;
		sigset_t signals, previous;
		for (i=0; i<TEMP_SLOTS && g_temp_active[i]; i++)
			;
		if (i == TEMP_SLOTS || !g_temp_dir_active)
			return NULL;
		sigemptyset(&signals);
		sigaddset(&signals, SIGINT);
		sigaddset(&signals, SIGTERM);
		sigprocmask(SIG_BLOCK, &signals, &previous);
		snprintf(g_temp_paths[i], sizeof(g_temp_paths[i]), "%s/gwXXXXXX", g_temp_dir);
		fd = mkstemp(g_temp_paths[i]);
		path = NULL;
		if (fd >= 0)
		{
			close(fd);
			path = strdup(g_temp_paths[i]);
			if (path)
				g_temp_active[i] = 1;
			else
				unlink(g_temp_paths[i]);
		}
		sigprocmask(SIG_SETMASK, &previous, NULL);
		return path;
	#endif
	return temp;
}

#ifndef _WIN32
static int temp_begin(void)
{
	char lock_path[MAX_PATH+40];
	struct dirent *entry;
	struct stat st;
	DIR *dir;
	int ok = 0;
	sigset_t signals, previous;

	/* The manager takes the same lock for updates to this destination. */
	snprintf(lock_path, sizeof(lock_path), "%s/.zserv-wad.lock", wad_dir);
	snprintf(g_temp_dir, sizeof(g_temp_dir), "%s/.getwad-download", wad_dir);
	g_temp_lock = open(lock_path, O_WRONLY|O_CREAT|O_NOFOLLOW, 0600);
	if (g_temp_lock < 0)
		return 0;
	if (flock(g_temp_lock, LOCK_EX) != 0)
		goto done;
	if (lstat(g_temp_dir, &st) == 0)
	{
		if (!S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077))
			goto done;
		dir = opendir(g_temp_dir);
		if (!dir)
			goto done;
		while ((entry = readdir(dir)) != NULL)
			if (strlen(entry->d_name) == 8 && !strncmp(entry->d_name, "gw", 2))
				unlinkat(dirfd(dir), entry->d_name, 0);
		closedir(dir);
		if (rmdir(g_temp_dir) != 0)
			goto done;
	}
	else if (errno != ENOENT)
		goto done;

	sigemptyset(&signals);
	sigaddset(&signals, SIGINT);
	sigaddset(&signals, SIGTERM);
	sigprocmask(SIG_BLOCK, &signals, &previous);
	if (mkdir(g_temp_dir, 0700) == 0)
		ok = g_temp_dir_active = 1;
	sigprocmask(SIG_SETMASK, &previous, NULL);
done:
	if (!ok)
	{
		close(g_temp_lock);
		g_temp_lock = -1;
	}
	return ok;
}

static void temp_cleanup_all(void)
{
	int i;
	for (i=0; i<TEMP_SLOTS; i++)
	{
		if (g_temp_active[i])
			unlink(g_temp_paths[i]);
		g_temp_active[i] = 0;
	}
	if (g_temp_dir_active)
		rmdir(g_temp_dir);
	g_temp_dir_active = 0;
}

void getwad_temp_on_signal(int sig)
{
	temp_cleanup_all();
	_exit(128+sig);
}

static void temp_remove(const char *path)
{
	int i;
	if (!path || path[0] == '\0')
		return;
	if (unlink(path) == 0 || errno == ENOENT)
		for (i=0; i<TEMP_SLOTS; i++)
			if (g_temp_active[i] && !strcmp(g_temp_paths[i], path))
				g_temp_active[i] = 0;
	free((void *)path);
}
#endif

static void delete_hrefs(char **hrefs)
{
	int i;

	if (!hrefs)
		return;
	for (i=0; hrefs[i]; i++)
		free(hrefs[i]);
	free(hrefs);
}

static char **find_hrefs(const char *fname, const char *base_url, const char *to_ignore[])
{
	FILE         *f;
	char         **hrefs, *thref;
	int          i,j,c,nrefs,len;
	char         temp[MAX_HREF_SIZE+1];
	char         combined[2*MAX_HREF_SIZE+1];
	static const char *preferred[] = {
		"doom",    "DOOM",   "Doom",
		"level",   "LEVEL",  "Level",
		"wad",     "WAD",    "Wad",
		"pk3",     "PK3",    "Pk3",
		"pk7",     "PK7",    "Pk7",
		"deh",     "DEH",    "Deh",
		"bex",     "BEX",    "Bex",
		NULL       };

	if ( (f=fopen(fname,READBIN)) == NULL )
		return NULL;
	if ( (hrefs=(char **)malloc((MAX_HREFS+1)*sizeof(char *))) == NULL )
	{
		fclose(f);
		return NULL;
	}
	memset(hrefs,0,(MAX_HREFS+1)*sizeof(char *));
	nrefs = 0;
	for (;;)
	{
		c = getc(f);
		AGAIN:
		if (c==EOF)
			break;
		if (c!='h' && c!='H')
			continue;
		c = getc(f);
		if (c!='r' && c!='R')
			goto AGAIN;
		c = getc(f);
		if (c!='e' && c!='E')
			goto AGAIN;
		c = getc(f);
		if (c!='f' && c!='F')
			goto AGAIN;
		c = getc(f);
		while (c==' ' || c=='\t')
			c = getc(f);
		if (c!='=')
			goto AGAIN;
		c = getc(f);
		while (c==' ' || c=='\t')
			c = getc(f);
		len = 0;
		if (c=='"')
			for (;;)
			{
				c = getc(f);
				if (c=='"' || c=='\r' || c=='\n' || c==EOF)
					break;
				if (len<MAX_HREF_SIZE)
					temp[len++] = (char) c;
			}
		else if (c=='\'')
			for (;;)
			{
				c = getc(f);
				if (c=='\'' || c=='\r' || c=='\n' || c==EOF)
					break;
				if (len<MAX_HREF_SIZE)
					temp[len++] = (char) c;
			}
		else
			for (;;)
			{
				if (c==' ' || c=='\t' || c=='>' || c=='\r' || c=='\n' || c==EOF)
					break;
				if (len<MAX_HREF_SIZE)
					temp[len++] = (char) c;
				c = getc(f);
			}
		if (len==0)
			continue;
		temp[len] = '\0';
		if (base_url)
			combine_url(base_url,temp,combined,sizeof(combined));
		else
			strcpy(combined,temp);

		/* A link is a file only when its own name, before '?' or '#', has an
		   extension. A search page also links its filters (?type=...&file=)
		   and its login (?go=/levels?file=). Neither names a file. */
		{
			const char *leaf = combined;
			const char *q;
			const char *dot = NULL;
			int k;
			for (k=0; combined[k]; k++)
				if (combined[k]=='/' || combined[k]=='\\')
					leaf = combined+k+1;
			q = leaf;
			while (*q && *q!='?' && *q!='#')
			{
				if (*q == '.')
					dot = q;
				q++;
			}
			if (!dot || dot+1 >= q)
				continue;
		}

		/* iddqd.ru wraps the file as download?idclick=<real url>. The wrapper
		   is a page. The value is the zip itself. */
		{
			char *idclick = strstr(combined, "idclick=");
			if (idclick)
			{
				char *real = idclick + 8;
				char *amp = strchr(real, '&');
				if (amp)
					*amp = '\0';
				if (IS_HTTP_URL(real) || IS_HTTPS_URL(real) || IS_FTP_URL(real))
					memmove(combined, real, strlen(real)+1);
			}
		}

		if (!IS_HTTP_URL(combined) && !IS_HTTPS_URL(combined) && !IS_FTP_URL(combined))
			continue;

		if (to_ignore)
		{
			for (i=0; to_ignore[i]; i++)
			{
				if (strstr(combined,to_ignore[i]))
					break;
			}
			if (to_ignore[i])
				continue;
		}

		if (nrefs >= MAX_HREFS)
			break;
		if ( (hrefs[nrefs]=strdup(combined)) == NULL )
			continue;
		nrefs++;
	}
	fclose(f);
	if (nrefs==0)
	{
		free(hrefs);
		return NULL;
	}
	/*
	 * Arrange the list, so that hrefs with the words "doom" or
	 * "level" or "wad" come out first. It helps
	 * a lot with the output of search engines.
	 */
	for (i=1; i<nrefs; i++)
	{
		for (j=0; preferred[j]; j++)
		{
			if (strstr(hrefs[i],preferred[j]))
				break;
		}
		if (preferred[j]==NULL)
			continue;
		thref = hrefs[i];
		for (j=i; j>0; j--)
			hrefs[j] = hrefs[j-1];
		hrefs[0] = thref;
	}
	return hrefs;
}

static BOOL end_test_1(const char *s, const char *tgt)
{
	int n1,n2;

	n1 = (int) strlen(s);
	n2 = (int) strlen(tgt);
	if (n1<n2)
		return FALSE;
	if (lstrcmpi(s+n1-n2,tgt))
		return FALSE;
	if (n1==n2)
		return TRUE;
	return ( strchr("/?=&\\",s[n1-n2-1]) != NULL );
}

static BOOL end_test_2(const char *s, const char *tgt)
{
	int   n1,n2;
	char  *p;

	if ( (p=strchr(s,'?')) == NULL )
		return FALSE;
	*p = '\0';
	n1 = (int) strlen(s);
	n2 = (int) strlen(tgt);
	if (n1<n2)
	{
		*p = '?';
		return FALSE;
	}
	if (lstrcmpi(s+n1-n2,tgt))
	{
		*p = '?';
		return FALSE;
	}
	*p = '?';
	if (n1==n2)
		return TRUE;
	return ( strchr("/?=&\\",s[n1-n2-1]) != NULL );
}

static BOOL url_ends_with(const char *s, const char *tgt)
{
	return (end_test_1(s,tgt) || end_test_2(s,tgt));
}

/*
 * Directory indexes link the archive, not the wad inside it. btsx_e2a_b2.wad
 * is published as ./btsx_e2a_b2.zip. A trailing ".zip" is the same request:
 * the archive is fetched and the wad of that basename is unpacked from it.
 * Anything else (btsx_e1a.zip holding btsx_e1a.wad) is left to the caller.
 */
static BOOL url_ends_with_zip_of(const char *s, const char *tgt)
{
	int   n1, n2;
	char  zipped[MAX_WADNAME+8];

	n2 = (int) strlen(tgt);
	if (n2<4 || lstrcmpi(tgt+n2-4,".wad"))
		return FALSE;
	if (n2+1 >= (int) sizeof(zipped))
		return FALSE;
	memcpy(zipped,tgt,n2-4);
	memcpy(zipped+n2-4,".zip",5);
	n1 = (int) strlen(s);
	n2 = (int) strlen(zipped);
	if (n1<n2)
		return FALSE;
	if (lstrcmpi(s+n1-n2,zipped))
		return FALSE;
	if (n1==n2)
		return TRUE;
	return ( strchr("/?=&\\",s[n1-n2-1]) != NULL );
}

/*
 * Filename of a link, up to '?' or '#'. The query is not part of the name:
 * iddqd.ru links the archive as uacultra.zip?file=uacultra.wad.
 * Returns the length copied into dest (already lowercased), or -1.
 */
static int url_leaf(const char *url, char *dest, int destsz)
{
	const char *leaf = url;
	const char *q;
	int k, n;

	if (!url || !dest || destsz < 2)
		return -1;
	for (k=0; url[k]; k++)
		if (url[k]=='/' || url[k]=='\\')
			leaf = url+k+1;
	q = leaf;
	while (*q && *q!='?' && *q!='#')
		q++;
	n = (int)(q - leaf);
	if (n <= 0 || n >= destsz)
		return -1;
	memcpy(dest, leaf, n);
	dest[n] = '\0';
	AnsiLower(dest);
	return n;
}

/* 0 when the archive stem is the basename (uacultra.zip for uacultra.wad).
   1 when the stem is that basename with the last character dropped
   (uacultr.zip for uacultra.wad).
   2 when the stem is the basename with a suffix after it. btsx_e1a.wad is
   published inside btsx_e1.zip, and btsx_e1a-1.1.4.zip holds the versioned
   member, not the name the config asks for. The body is still not fetched
   until the central directory names a file still wanted.
   -1 when the stem is shorter by more than one letter, or does not start
   with the basename. Those archives are not opened. */
static int basename_rank(const char *stem, int stem_len, const char *base, int base_len)
{
	if (stem_len <= 0 || base_len <= 0)
		return -1;
	if (stem_len == base_len)
		return memcmp(stem, base, base_len) ? -1 : 0;
	if (stem_len == base_len - 1)
		return memcmp(stem, base, stem_len) ? -1 : 1;
	if (stem_len > base_len && memcmp(stem, base, base_len) == 0)
		return 2;
	return -1;
}

static const char *file_header(const char *fname)
{
	FILE         *f;
	static char  buf[16];

	memset(buf,0,16);
	if ( (f=fopen(fname,READBIN)) != NULL )
	{
		fread(buf,4,1,f);
		fclose(f);
	}
	return buf;
}

static const char *target_name(req_type tt)
{
	return  (tt==REQ_ZIP) ? target_zipname :
	        (tt==REQ_PK3) ? target_pk3name :
	        (tt==REQ_PK7) ? target_pk7name :
	        (tt==REQ_WAD) ? target_wadname :
	        (tt==REQ_DEH) ? target_dehname :
	        (tt==REQ_BEX) ? target_bexname :
	                        target_basename;
}

static uint32_t wad_le32(const unsigned char *p)
{
	return (uint32_t)p[0] | (uint32_t)p[1]<<8 | (uint32_t)p[2]<<16 | (uint32_t)p[3]<<24;
}

/* A raw transfer can end cleanly without a Content-Length. Check the actual
 * directory and every data lump before putting a .wad under its final name. */
static int valid_wad(const char *path)
{
	struct stat st;
	unsigned char buf[16];
	uint32_t count, directory, offset, length;
	int ok = 0;
	FILE *f = fopen(path, READBIN);
	if (!f)
		return -1;
	if (fstat(fileno(f), &st) != 0)
	{
		fclose(f);
		return -1;
	}
	if (st.st_size < 12 || fread(buf, 1, 12, f) != 12 ||
	    (memcmp(buf, "IWAD", 4) && memcmp(buf, "PWAD", 4)))
		goto done;
	count = wad_le32(buf+4);
	directory = wad_le32(buf+8);
	if (directory < 12 || (uint64_t)directory + (uint64_t)count*16 > (uint64_t)st.st_size)
		goto done;
	if (fseek(f, directory, SEEK_SET))
	{
		ok = -1;
		goto done;
	}
	while (count--)
	{
		if (fread(buf, 1, sizeof(buf), f) != sizeof(buf))
			goto done;
		offset = wad_le32(buf);
		length = wad_le32(buf+4);
		if (length && (offset < 12 || (uint64_t)offset + length > (uint64_t)st.st_size))
			goto done;
	}
	ok = 1;
done:
	if (ferror(f))
		ok = -1;
	fclose(f);
	return ok;
}

/* A ZIP can supply another requested WAD without supplying the current one.
   Only a verified target on disk can turn that into success. */
static int target_wad_ready(void)
{
	return installed_index(target_wadname) >= 0 &&
	       valid_wad(make_outname(wad_dir,target_wadname)) == 1;
}

static int target_found_in_probe(void)
{
	/* For a bare name, follow the same preference as ZIP extraction. A
	 * probe cannot satisfy a request for the archive itself. */
	static const req_type types[] = { REQ_PK3, REQ_PK7, REQ_WAD, REQ_DEH, REQ_BEX };
	unsigned i;
	if (target_type == REQ_ZIP)
		return 0;
	if (target_type == REQ_WAD)
		return target_wad_ready();
	if (target_type != REQ_UNSPECIFIED)
		return installed_index(target_name(target_type)) >= 0;
	for (i=0; i<countof(types); i++)
		if (installed_index(target_name(types[i])) >= 0)
			return 1;
	return 0;
}

static const char *publish_file(const char *part, const char *dest)
{
	const char *ext = strrchr(dest, '.');
	struct stat st;
	if (stat(part, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size == 0)
		return "Empty or unreadable download" EOL;
	if (ext && !lstrcmpi(ext, ".wad") && valid_wad(part) != 1)
		return "Incomplete or invalid Doom WAD" EOL;
	if (ext && !lstrcmpi(ext, ".pk7") && memcmp(file_header(part), "7z\xbc\xaf", 4))
		return "Invalid PK7 file" EOL;
	if (ext && (!lstrcmpi(ext, ".zip") || !lstrcmpi(ext, ".pk3")))
	{
		unzFile zip = unzOpen(part);
		if (!zip)
			return "Incomplete or invalid ZIP file" EOL;
		unzClose(zip);
	}
	if (rename(part, dest) != 0)
		return "Cannot publish downloaded file" EOL;
	return NULL;
}

static BOOL zip_extract(const char *zipname, const char *fname_in_zip,
		const char *dest, int case_sensitive, int discard_path, char **s)
{
#if _WIN32
	return zip_extract_to(zipname, fname_in_zip, dest, case_sensitive, discard_path, s);
#else
	char *part = new_tempfile();
	BOOL ok = FALSE;
	if (!part)
	{
		*s = "Cannot create temporary output file" EOL;
		return FALSE;
	}
	if (zip_extract_to(zipname, fname_in_zip, part, case_sensitive, discard_path, s))
	{
		const char *error = publish_file(part, dest);
		*s = (char *)error;
		ok = (error == NULL);
	}
	temp_remove(part);
	return ok;
#endif
}

static const char *copy_file_to(const char *infile,const char *outfile)
{
	size_t  nread;
	int ok;
	FILE    *fin, *fout;
	char    buf[8192];

	if ( (fin=fopen(infile,READBIN)) == NULL)
		return "Cannot read temp file" EOL;
	if ( (fout=fopen(outfile,WRITEBIN)) == NULL )
	{
		fclose(fin);
		return "Cannot write output file" EOL;
	}
	while ((nread = fread(buf,1,sizeof(buf),fin)) != 0)
	{
		if (nread != fwrite(buf,1,nread,fout))
		{
			fclose(fin);
			fclose(fout);
			remove(outfile);
			return "Cannot write WAD file" EOL;
		}
	}
	ok = !ferror(fin);
	if (fclose(fout) != 0)
		ok = 0;
	fclose(fin);
	if (ok)
		return NULL;
	remove(outfile);
	return "Cannot finish copying WAD file" EOL;
}

static const char *copy_file(const char *infile,const char *outfile)
{
#if _WIN32
	return copy_file_to(infile, outfile);
#else
	/* The source is already a closed transfer file in our staging directory. */
	return publish_file(infile, outfile);
#endif
}

static void log_rejected_candidate(getwad_parms *gwp)
{
	if (gwp->please_stop)
		return;
	log_out(gwp, "Candidate did not install the requested file; continuing search." EOL);
}

static int filesize(const char *fname)
{
	struct stat stbuf;

	memset(&stbuf,0, sizeof(stbuf));
	return (stat(fname, &stbuf)==0) ? stbuf.st_size : -1;
}

static BOOL handle_zip_or_wad(getwad_parms *gwp,const char *fname,const char *urlname)
{
	int             j, fsize;
	const char      *hdr, *stry[2], *cerrmsg, *tgtname;
	char            *errmsg, *outname;
	req_type        tt;
	static req_type def_types[] = { REQ_PK3, REQ_PK7, REQ_WAD, REQ_DEH, REQ_BEX };

	fsize = filesize(fname);
	hdr = file_header(fname);

	//-----------------------------------------------------------------

	// It's a zip (or pk3) file
	if (!memcmp(hdr,"PK",2))
	{
		switch (target_type)		// What are we looking for?
		{
			case REQ_ZIP:
			{
				outname = make_outname(wad_dir,target_zipname);
				cerrmsg = copy_file(fname,outname);
				if (!cerrmsg)
				{
					cerrmsg = "SUCCESS!" EOL EOL "ZIP FILE INSTALLED." EOL;
					gwp->success = TRUE;
				}
				log_out(gwp,cerrmsg);
				return TRUE;
			}
			case REQ_PK3:
			{
				if (url_ends_with(urlname,target_pk3name) )
				{
					outname = make_outname(wad_dir,target_pk3name);
					cerrmsg = copy_file(fname,outname);
					if (!cerrmsg)
					{
						cerrmsg = "SUCCESS!" EOL EOL "PK3 FILE INSTALLED." EOL;
						gwp->success = TRUE;
					}
					log_out(gwp,cerrmsg);
					return TRUE;
				}
				log_out(gwp,"Opening ZIP file...");
				outname = make_outname(wad_dir,target_pk3name);
				if (!zip_extract(fname, target_pk3name, outname, 0, 1, &errmsg))
				{
					log_out(gwp,errmsg);
					log_out(gwp,EOL EOL);
					return TRUE;
				}
				hdr = file_header(outname);
				if (memcmp(hdr,"PK",2))
				{
					log_out(gwp,"This is not a valid PK3 file" EOL EOL);
					remove(outname);
					return TRUE;
				}
				log_out(gwp,"SUCCESS!" EOL EOL "PK3 FILE INSTALLED." EOL);
				gwp->success = TRUE;
				break;
			}
			case REQ_PK7:
			{
				log_out(gwp,"Opening ZIP file...");
				outname = make_outname(wad_dir,target_pk7name);
				if (!zip_extract(fname, target_pk7name, outname, 0, 1, &errmsg))
				{
					log_out(gwp,errmsg);
					log_out(gwp,EOL EOL);
					return TRUE;
				}
				hdr = file_header(outname);
				if (memcmp(hdr,"7z",2))
				{
					log_out(gwp,"This is not a valid PK7 file" EOL EOL);
					remove(outname);
					return TRUE;
				}
				log_out(gwp,"SUCCESS!" EOL EOL "PK7 FILE INSTALLED." EOL);
				gwp->success = TRUE;
				break;
			}
			case REQ_DEH:
			{
				log_out(gwp,"Opening ZIP file...");
				outname = make_outname(wad_dir,target_dehname);
				if (!zip_extract(fname, target_dehname, outname, 0, 1, &errmsg))
				{
					log_out(gwp,errmsg);
					log_out(gwp,EOL EOL);
					return TRUE;
				}
				log_out(gwp,"SUCCESS!" EOL EOL "DEH FILE INSTALLED." EOL);
				gwp->success = TRUE;
				break;
			}
			case REQ_BEX:
			{
				log_out(gwp,"Opening ZIP file...");
				outname = make_outname(wad_dir,target_bexname);
				if (!zip_extract(fname, target_bexname, outname, 0, 1, &errmsg))
				{
					log_out(gwp,errmsg);
					log_out(gwp,EOL EOL);
					return TRUE;
				}
				log_out(gwp,"SUCCESS!" EOL EOL "BEX FILE INSTALLED." EOL);
				gwp->success = TRUE;
				break;
			}
			case REQ_WAD:
			{
				int got;
				log_out(gwp,"Opening ZIP file...");
				got = install_wanted_from_zip(gwp, fname);
			if (got > 0 && target_wad_ready())
				{
					log_out(gwp,"SUCCESS!" EOL EOL "WAD FILE INSTALLED." EOL);
					gwp->success = TRUE;
					break;
				}
				outname = make_outname(wad_dir,target_wadname);
				if (!zip_extract(fname, target_wadname, outname, 0, 1, &errmsg))
				{
					log_out(gwp,errmsg);
					log_out(gwp,EOL EOL);
					return TRUE;
				}
				log_out(gwp,"SUCCESS!" EOL EOL "WAD FILE INSTALLED." EOL);
				gwp->success = TRUE;
				break;
			}
			default:
			{
				log_out(gwp,"Opening ZIP file...");
				for (j=0;  j<countof(def_types);  j++)
				{
					tt = def_types[j];
					tgtname = target_name(tt);
					outname = make_outname(wad_dir,tgtname);

					if (!zip_extract(fname, tgtname, outname, 0, 1, &errmsg))
					{
						if (memcmp(errmsg,"Cannot find ",12))
						{
							log_out(gwp,errmsg);
							log_out(gwp,EOL EOL);
						}
						continue;
					}

					// Some file types can be checked a bit more thoroughly
					if (tt==REQ_PK3)
					{
						hdr = file_header(outname);
						if (memcmp(hdr,"PK",2))
						{
							log_out(gwp,"This is not a valid PK3 file" EOL EOL);
							remove(outname);
							continue;
						}
					}
					else if (tt==REQ_PK7)
					{
						hdr = file_header(outname);
						if (memcmp(hdr,"7z",2))
						{
							log_out(gwp,"This is not a valid PK7 file" EOL EOL);
							remove(outname);
							continue;
						}
					}
					else if (tt==REQ_ZIP)
					{
						hdr = file_header(outname);
						if (memcmp(hdr,"PK",2))
						{
							log_out(gwp,"This is not a valid ZIP file" EOL EOL);
							remove(outname);
							continue;
						}
					}
					else if (tt==REQ_WAD)
					{
						hdr = file_header(outname);
						if (memcmp(hdr,"PWAD",4) && memcmp(hdr,"IWAD",4))
						{
							log_out(gwp,"This is not a valid Doom WAD file" EOL EOL);
							remove(outname);
							continue;
						}
					}
					// If you reach this point, it's a success; so get out
					log_out(gwp,"SUCCESS!" EOL EOL "FILE INSTALLED." EOL);
					gwp->success = TRUE;
					break;
				}
				if (!gwp->success)
					log_out(gwp,"Cannot find any suitable ZIP, PK3, PK7, WAD, DEH or BEX file." EOL EOL);
				break;
			}
		}

		// If we found something, then also check for a readme file
		if (gwp->success)
		{
			stry[0] = target_txtname;
			stry[1] = "readme.txt";
			outname = make_outname(wad_dir,target_txtname);
			for (j=0; j<2; j++)
				if (zip_extract(fname, stry[j], outname, 0, 1, &errmsg))
				{
					break;
				}
				else
				{
					if (memcmp(errmsg,"Cannot find ",12))
					{
						log_out(gwp,errmsg);
						log_out(gwp,EOL EOL);
					}
				}
		}
		return TRUE;
	}

	//-----------------------------------------------------------------
	if (!memcmp(hdr,"7z",2))
	{
		log_out(gwp,"LOOKS LIKE A PK7 FILE." EOL EOL);
		if (target_type!=REQ_PK7 && target_type!=REQ_UNSPECIFIED)
		{
			log_out(gwp,"We're not looking for PK7s." EOL EOL);
			return TRUE;
		}
		if (url_ends_with(urlname,target_pk7name) )
		{
			outname = make_outname(wad_dir,target_pk7name);
			cerrmsg = copy_file(fname,outname);
			if (!cerrmsg)
			{
				cerrmsg = "SUCCESS!" EOL EOL "PK7 FILE INSTALLED." EOL;
				gwp->success = TRUE;
			}
			log_out(gwp,cerrmsg);
			return TRUE;
		}
		return TRUE;
	}

	//-----------------------------------------------------------------

	if (!memcmp(hdr,"PWAD",4) || !memcmp(hdr,"IWAD",4))
	{
		log_out(gwp,"LOOKS LIKE A PWAD/IWAD FILE." EOL EOL);
		if (target_type!=REQ_WAD && target_type!=REQ_UNSPECIFIED)
		{
			log_out(gwp,"We're not looking for WADs." EOL EOL);
			return TRUE;
		}
		if (!url_ends_with(urlname,target_wadname) )
		{
			log_out(gwp,"This is NOT the WAD we're looking for." EOL EOL);
			return TRUE;
		}
		outname = make_outname(wad_dir,target_wadname);
		cerrmsg = copy_file(fname,outname);
		if (!cerrmsg)
		{
			cerrmsg = "SUCCESS!" EOL EOL "WAD FILE INSTALLED." EOL;
			gwp->success = TRUE;
		}
		log_out(gwp,cerrmsg);
		return TRUE;
	}

	//-----------------------------------------------------------------

	if (fsize > 40)			// Some web sites return a small empty html file indicating failure. Try to foil it.
	{
		if (url_ends_with(urlname,target_dehname))
		{
			if (target_type!=REQ_DEH && target_type!=REQ_UNSPECIFIED)
			{
				log_out(gwp,"We're not looking for DEH files." EOL EOL);
				return TRUE;
			}
			outname = make_outname(wad_dir,target_dehname);
			cerrmsg = copy_file(fname,outname);
			if (!cerrmsg)
			{
				cerrmsg = "SUCCESS!" EOL EOL "DEH FILE INSTALLED." EOL;
				gwp->success = TRUE;
			}
			log_out(gwp,cerrmsg);
			return TRUE;
		}

		//-----------------------------------------------------------------

		if (url_ends_with(urlname,target_bexname))
		{
			if (target_type!=REQ_BEX && target_type!=REQ_UNSPECIFIED)
			{
				log_out(gwp,"We're not looking for BEX files." EOL EOL);
				return TRUE;
			}
			outname = make_outname(wad_dir,target_bexname);
			cerrmsg = copy_file(fname,outname);
			if (!cerrmsg)
			{
				cerrmsg = "SUCCESS!" EOL EOL "BEX FILE INSTALLED." EOL;
				gwp->success = TRUE;
			}
			log_out(gwp,cerrmsg);
			return TRUE;
		}
	}

	//-----------------------------------------------------------------

	return FALSE;
}

/* A search page (%s in the URL that was fetched) and a directory listing
   are matched the same way. The wad itself, then the zip of that exact
   basename. After both miss: the zip one letter shorter, then a longer
   zip whose name starts with that basename. A longer zip is downloaded
   only when its directory names a file still wanted. Anything that does
   not start with the basename is not opened. */
static int page_is_search;
/* 1 while the link was chosen because its name is close to the basename,
   not because it is the exact file. Such a link is kept only when its
   directory names a file still wanted. */
static int href_is_near;
static void parse_page(getwad_parms *gwp, const char *fname, const char *base_url, int level);
/* inet_fetch writes the final URL here. One buffer, not a 4 KB array on
   every try_page and take_href frame: those frames sit under parse_page,
   and a directory of ordinary links overflowed the stack. */
static char real_url_buf[4096];

/* Try one link. 1 when this wad is now installed.
   The file named by tempname belongs to the caller. This never removes it. */
static int take_href(getwad_parms *gwp, const char *href, const char *tempname, int level)
{
	transfer_parms   tp;
	inet_error_type  iet;

	/* A near name is not the file. Read its directory first. A server that
	   answers 206 lists the members without the body, and the archive is
	   downloaded only when one of those members is still wanted. A server
	   that answers 200 is left alone. */
	if (href_is_near)
	{
		if (probe_zip_directory(gwp, href))
		{
			if (target_found_in_probe())
			{
				gwp->success = TRUE;
				return 1;
			}
		}
		log_rejected_candidate(gwp);
		return 0;
	}

	tp.first_bytes = TRUE;
	tp.gwp         = gwp;
	tp.f           = NULL;
	tp.fd          = open(tempname, O_WRONLY|O_CREAT|O_TRUNC, 0666);
	if (tp.fd < 0)
	{
		log_out(gwp,"Cannot open temp file" EOL);
		return 0;
	}
	SendMessage(gwp->hpb,PBM_SETPOS,0,0);
	iet = inet_fetch((char *)href,page_transfer,transfer_reset,page_status,0,0,NULL,&tp,TRANSFER_LIMIT,real_url_buf);
	if (close(tp.fd))
		iet = INETERR_CANNOTREAD;
	tp.fd = -1;
	if (gwp->please_stop || iet!=INETERR_NOERROR)
	{
		log_rejected_candidate(gwp);
		return 0;
	}
	if (handle_zip_or_wad(gwp,tempname,real_url_buf))
	{
		if (!gwp->success)
			log_rejected_candidate(gwp);
		return gwp->success ? 1 : 0;
	}
	/*
	 * This appears to be an HTML file rather than a ZIP file.
	 * Try parsing it (recursion to one level only). The followed page is a
	 * listing of one file, so its links are taken by the exact name.
	 */
	if (level < 1)
	{
		int was_search = page_is_search;
		log_out(gwp,"This is NOT a ZIP, PK3, PK7, DEH, BEX or WAD file. Trying to parse it as HTML..." EOL EOL);
		page_is_search = 0;
		parse_page(gwp,tempname,real_url_buf,level+1);
		page_is_search = was_search;
		return gwp->success ? 1 : 0;
	}
	log_out(gwp,"This is NOT a ZIP, PK3, PK7, DEH, BEX or WAD file. Ignoring it..." EOL EOL);
	return 0;
}

static void parse_page(getwad_parms *gwp, const char *fname, const char *base_url, int level)
{
	char             *tempname, **hrefs;
	int              i, j, found;
	const char       *tgt[REQ_TYPECOUNT];
	char             leaf[MAX_HREF_SIZE+1];
	int              shorter[64];
	int              longer[64];
	int              nshorter, nlonger;
	int              bn, li;

	if (handle_zip_or_wad(gwp,fname,base_url))
		return;
	hrefs = find_hrefs(fname,base_url,NULL);
	if (!hrefs)
	{
		log_out(gwp,"No HREFs found" EOL EOL);
		return;
	}
	if ( (tempname=new_tempfile()) == NULL )
	{
		log_out(gwp,"Cannot create temp filename" EOL);
		delete_hrefs(hrefs);
		return;
	}
	for (i=0; i<countof(tgt); i++)
		tgt[i] = NULL;

	tgt[0] = target_zipname;
	switch (target_type)
	{
		case REQ_ZIP:
			break;
		case REQ_PK3:
			tgt[1] = target_pk3name;
			break;
		case REQ_PK7:
			tgt[1] = target_pk7name;
			break;
		case REQ_WAD:
			tgt[1] = target_wadname;
			break;
		case REQ_DEH:
			tgt[1] = target_dehname;
			break;
		case REQ_BEX:
			tgt[1] = target_bexname;
			break;
		case REQ_UNSPECIFIED:
			tgt[1] = target_pk3name;
			tgt[2] = target_pk7name;
			tgt[3] = target_wadname;
			tgt[4] = target_dehname;
			tgt[5] = target_bexname;
			break;
	}

	bn = (int)strlen(target_basename);
	nshorter = 0;
	nlonger = 0;

	/*
	 * Archives that are not the exact name. Rank 1 is one letter shorter.
	 * Rank 2 is longer and starts with the basename (btsx_e1.zip when the
	 * request is btsx_e1a.wad). The exact zip is taken in the loop below,
	 * together with the wad itself. A stem that does not start with the
	 * basename is not queued, so the directory is not walked zip by zip.
	 */
	for (i=0; hrefs[i]; i++)
	{
		int hn, stem, rank;

		if (!enable_ftp && IS_FTP_URL(hrefs[i]))
			continue;
		hn = url_leaf(hrefs[i], leaf, (int)sizeof(leaf));
		if (hn < 4)
			continue;
		if (lstrcmpi(leaf+hn-4, ".zip"))
			continue;
		stem = hn - 4;
		rank = basename_rank(leaf, stem, target_basename, bn);
		if (rank == 1 && nshorter < 64)
			shorter[nshorter++] = i;
		else if (rank == 2 && nlonger < 64)
			longer[nlonger++] = i;
	}

	for (i=0; hrefs[i]; i++)
	{
		if (gwp->please_stop || gwp->success)
			break;
		if (!enable_ftp && IS_FTP_URL(hrefs[i]))
			continue;

		/* The file itself, then the zip of that exact basename. The zip one
		   letter shorter is not this case: it is tried only after both miss. */
		found = 0;
		for (j=0; tgt[j]; j++)
		{
			if (url_ends_with(hrefs[i],tgt[j]) ||
			    url_ends_with_zip_of(hrefs[i],tgt[j]))
			{
				found = 1;
				break;
			}
		}
		if (!found)
			continue;
		if (take_href(gwp, hrefs[i], tempname, level))
			break;
	}

	/* Not the exact name. Only after the file itself and the exact zip
	   missed. The directory is read first; the body is fetched only when
	   that directory names a file still wanted. One letter shorter comes
	   before a longer name, so uacultr.zip is still tried ahead of a pack
	   that merely starts with the basename. */
	if (!gwp->success && !gwp->please_stop)
	{
		href_is_near = 1;
		for (li=0; li<nshorter && !gwp->success && !gwp->please_stop; li++)
			take_href(gwp, hrefs[shorter[li]], tempname, level);
		for (li=0; li<nlonger && !gwp->success && !gwp->please_stop; li++)
			take_href(gwp, hrefs[longer[li]], tempname, level);
		href_is_near = 0;
	}
	delete_hrefs(hrefs);
	temp_remove(tempname);
}

/* A transport error or a rejected file leaves success false; only
   installation ends the search for the current name. */
static void try_page(getwad_parms *gwp, char *page_url, int is_search)
{
	transfer_parms   tp;
	inet_error_type  iet;
	char             *tempname;

	gwp->success = FALSE;
	if (gwp->please_stop || (!enable_ftp && IS_FTP_URL(page_url)))
		return;
	if ( (tempname=new_tempfile()) == NULL )
	{
		log_out(gwp,"Cannot create temp filename" EOL);
		return;
	}
	tp.first_bytes = TRUE;
	tp.gwp         = gwp;
	tp.f           = NULL;
	tp.fd          = open(tempname, O_WRONLY|O_CREAT|O_TRUNC, 0666);
	if (tp.fd < 0)
	{
		log_out(gwp,"Cannot open temp file" EOL);
		temp_remove(tempname);
		return;
	}
	SendMessage(gwp->hpb,PBM_SETPOS,0,0);
	iet = inet_fetch(page_url, page_transfer, transfer_reset, page_status, 0, 0, NULL, &tp, TRANSFER_LIMIT, real_url_buf);
	if (close(tp.fd))
		iet = INETERR_CANNOTREAD;
	tp.fd = -1;
	if (iet!=INETERR_NOERROR || gwp->please_stop)
	{
		temp_remove(tempname);
		log_rejected_candidate(gwp);
		return;
	}
	/* The fetched URL no longer contains %s: the caller already substituted
	   the filename. is_search is taken from the template, before that. */
	page_is_search = is_search;
	parse_page(gwp,tempname,real_url_buf,0);
	temp_remove(tempname);
}

static BOOL get_next_wadname(char **pargs)
{
	int   n;
	char  *wadname;

	*pargs = get_arg(*pargs,&wadname);
	if (!wadname || *wadname=='\0')
		return FALSE;

	strcpymax(target_basename,wadname,MAX_WADNAME-4);

	AnsiLower(target_basename);
	n = (int) strlen(target_basename);

	target_type = REQ_UNSPECIFIED;
	if (n>4)
	{
		if (!strcmp(target_basename+n-4,".zip"))
		{
			target_type = REQ_ZIP;
			target_basename[n-4] = '\0';
		}
		else if (!strcmp(target_basename+n-4,".pk3"))
		{
			target_type = REQ_PK3;
			target_basename[n-4] = '\0';
		}
		else if (!strcmp(target_basename+n-4,".pk7"))
		{
			target_type = REQ_PK7;
			target_basename[n-4] = '\0';
		}
		else if (!strcmp(target_basename+n-4,".wad"))
		{
			target_type = REQ_WAD;
			target_basename[n-4] = '\0';
		}
		else if (!strcmp(target_basename+n-4,".deh"))
		{
			target_type = REQ_DEH;
			target_basename[n-4] = '\0';
		}
		else if (!strcmp(target_basename+n-4,".bex"))
		{
			target_type = REQ_BEX;
			target_basename[n-4] = '\0';
		}
	}

	sprintf(target_zipname, "%s.zip", target_basename);
	sprintf(target_txtname, "%s.txt", target_basename);
	sprintf(target_pk3name, "%s.pk3", target_basename);
	sprintf(target_pk7name, "%s.pk7", target_basename);
	sprintf(target_wadname, "%s.wad", target_basename);
	sprintf(target_dehname, "%s.deh", target_basename);
	sprintf(target_bexname, "%s.bex", target_basename);

	return TRUE;
}

static BOOL has_replaceable_param(const char *s)
{
	char c;

	while (*s)
	{
		c = *s++;
		if (c != '%')
			continue;
		c = *s++;
		if (c == 's')
			return TRUE;
	}
	return FALSE;
}

static void get_master_search_list(getwad_parms *gwp)
{
	int              i, nmaster, nmasterpages, attempt, n, j;
	transfer_parms   tp;
	inet_error_type  iet;
	FILE             *f;
	char             *tempname;
	char             *master[MAX_PREDEF], buf[MAX_HREF_SIZE+1];

	tempname = NULL;
	log_out(gwp,"FETCHING THE SEARCH LIST..." EOL EOL);

	for (i=0; master_pages[i]; i++)
		;
	nmasterpages = i;
	srand( (unsigned) time(NULL) );

	i = rand() % nmasterpages;
	for (attempt=0;  attempt<nmasterpages;  i=(i+1) % nmasterpages, attempt++)
	{
		/* temp_remove frees the name. The next mirror needs its own file,
		   or the fopen below uses the pointer just freed. */
		if ( (tempname=new_tempfile()) == NULL )
		{
			log_out(gwp,"Cannot create temp file" EOL);
			return;
		}
		tp.first_bytes = TRUE;
		tp.gwp = gwp;
		tp.fd = -1;
		if ( (tp.f=fopen(tempname,WRITEBIN)) == NULL )
		{
			log_out(gwp,"Cannot open temp file" EOL);
			temp_remove(tempname);
			tempname = NULL;
			continue;
		}
		SendMessage(gwp->hpb,PBM_SETPOS,0,0);
		iet = inet_fetch(master_pages[i], page_transfer, transfer_reset, page_status, 0, 0, NULL, &tp, TRANSFER_LIMIT, NULL);
		if (fclose(tp.f))
			iet = INETERR_CANNOTREAD;
		if (gwp->please_stop)
		{
			temp_remove(tempname);
			return;
		}
		if (iet!=INETERR_NOERROR)
		{
			temp_remove(tempname);
			tempname = NULL;
			continue;
		}
		if ( (f=fopen(tempname,"r")) == NULL )
		{
			log_out(gwp,"Cannot read temp file" EOL);
			temp_remove(tempname);
			tempname = NULL;
			continue;
		}
		nmaster = 0;
		while ( fgets(buf,sizeof(buf)-1,f) )
		{
			n = (int) strlen(buf);
			if (n>0 && buf[n-1]=='\n')
				buf[--n] = '\0';
			if (!url_ok(buf))
				continue;
			/* The published list is still the old http paths. The directories
			   moved. Store the page that actually lists the files. */
			if (!strcmp(buf,"http://downloads.zdaemon.org/wads/") || !strcmp(buf,"https://downloads.zdaemon.org/wads/"))
				strcpy(buf,"https://downloads.zdaemon.org/wads/");
			else if (!strcmp(buf,"http://duinj.af-domains.net/wads/") || !strcmp(buf,"https://duinj.af-domains.net/wads/"))
				strcpy(buf,"https://duinj.af-domains.net/?RCMD=WBROWSE");
			else if (!strcmp(buf,"http://duinj.af-domains.net/downloads/tns/tns_wads/") || !strcmp(buf,"https://duinj.af-domains.net/downloads/tns/tns_wads/"))
				strcpy(buf,"https://duinj.af-domains.net/?RCMD=DBROWSE&drc=tns/tns_wads");
			else if (!strcmp(buf,"http://lap.zdaemon.org/") || !strcmp(buf,"https://lap.zdaemon.org/"))
				strcpy(buf,"https://lap.zdaemon.org/");
			else if (!strncmp(buf,"http://doom.dogsoft.net/",23) || !strncmp(buf,"https://doom.dogsoft.net/",24))
				strcpy(buf,"https://doom.dogsoft.net/getwad.php?search=%s");
			else if (!strncmp(buf,"http://",7) && n+1 < (int)sizeof(buf)-1)
			{
				memmove(buf+8, buf+7, (size_t)n-7+1);
				memcpy(buf,"https://",8);
			}
			if (nmaster>=MAX_PREDEF)
				break;
			if ( (master[nmaster]=strdup(buf)) != NULL )
				nmaster++;
		}
		fclose(f);
		temp_remove(tempname);
		tempname = NULL;
		if (nmaster==0) continue;

		#if _WIN32
			sprintf(buf,"%d",nmaster);
			WritePrivateProfileString(g_ini_section,"nmaster",buf,g_ini_name);
			for (j=0; j<nmaster; j++)
			{
				sprintf(buf,"master%03d",j);
				WritePrivateProfileString(g_ini_section,buf,master[j],g_ini_name);
			}
		#else
		{
			int   use_google, enable_ftp;
			char  wad_dir[MAX_PATH+1];

			use_google = GetPrivateProfileInt(g_ini_section,"use_google",1,g_ini_name);
			enable_ftp = GetPrivateProfileInt(g_ini_section,"enable_ftp",1,g_ini_name);
			GetPrivateProfileString(g_ini_section,"wad_dir","",wad_dir,MAX_PATH-1,g_ini_name);
			ltrim(wad_dir);
			rtrim(wad_dir);
			f = fopen(g_ini_name,"w");
			if (f)
			{
				static const char *hdr =
				";----------------------------------------------------------------------\n"
				"; Place this file in /usr/local/etc and edit it according to your\n"
				"; preferences. In most cases you will not need to edit the predefined\n"
				"; locations searched by GetWAD. However you need to MAKE SURE that\n"
				"; the \"wad_dir\" entry points to the correct directory containing the\n"
				"; WAD files. The directory MUST exist and the user running GetWAD\n"
				"; must have WRITE permissions to it.\n"
				";----------------------------------------------------------------------\n"
				"[Options]\n";
		
				fprintf(f,"%s",hdr);
				fprintf(f,"wad_dir=%s\n",wad_dir);
				fprintf(f,"use_google=%d\n",use_google);
				fprintf(f,"enable_ftp=%d\n",enable_ftp);
				fprintf(f,"google_url=%s\n",google_url);
				fprintf(f,"nmaster=%d\n",nmaster);
				for (j=0; j<nmaster; j++)
					fprintf(f,"master%03d=%s\n",j,master[j]);
				/* The published master list does not name these. A refresh
				   would drop them, so they are written back here.
				   dogsoft is a search (%s). The master copy above is the
				   same search, rewritten from the old getwad.php line. */
				fprintf(f,"nextra=5\n");
				fprintf(f,"extra000=https://monkey.zdaemon.org/wads/\n");
				/* idgames packs are filed by the pack name. btsx_e1.zip
				   holds btsx_e1a.wad. The mirror is a directory of those
				   packs. The api line below is the search, and it is not
				   this directory. */
				fprintf(f,"extra001=https://youfailit.net/pub/idgames/levels/doom2/megawads/\n");
				fprintf(f,"extra002=https://www.doomworld.com/idgames/api/api.php?action=search&type=filename&out=html&query=%%s\n");
				fprintf(f,"extra003=https://iddqd.ru/levels?file=%%s\n");
				fprintf(f,"extra004=https://doom.dogsoft.net/getwad.php?search=%%s\n");
				fclose(f);
			}
		}
		#endif
		for (j=0; j<nmaster; j++)
			free(master[j]);
		break;
	}
}

static void back_work(void *pv)
{
	getwad_parms      *gwp;
	transfer_parms    tp;
	inet_error_type   iet;
	int               i, nwads, nsuccess, j, npages;
	char              *tempname,**hrefs, **spages;
	const char        *tgt[REQ_TYPECOUNT];
	char              search_page[MAX_HREF_SIZE+MAX_WADNAME+1+16], temp_spage[MAX_HREF_SIZE+MAX_WADNAME+1+16];
	const char *google_page = google_url[0] ? google_url : google_url_default;
	static const char *google_ignore[] = { ".google.com/", "/search?q=cache:", NULL };

	gwp = (getwad_parms *) pv;
	gwp->running = TRUE;

	nwads = nsuccess = 0;

	if (getwad_version != 1)
	{
		char temp_dir[MAX_PATH+1];

		if (GetPrivateProfileInt(g_ini_section,"refresh_master",1,g_ini_name))
			get_master_search_list(gwp);
		strcpy(temp_dir,wad_dir);
		read_params(temp_dir,TRUE);
	}

	if (!gwp->please_stop)
	{
		remember_wanted(gwp->pargs);
		while (get_next_wadname(&(gwp->pargs)))
		{
			sprintf(search_page,"SEARCHING FOR %s..." EOL EOL, target_name(target_type) );
			log_out(gwp,search_page);

			if (target_type==REQ_WAD && target_wad_ready())
			{
				/* An earlier archive already held this name. Say so here,
				   the same way a search that installs it says so. */
				log_out(gwp, "INSTALLED ");
				log_out(gwp, target_wadname);
				log_out(gwp, EOL);
				gwp->success = TRUE;
				nwads++;
				nsuccess++;
				continue;
			}
			gwp->success = FALSE;
#if !_WIN32
			if (target_type==REQ_WAD)
			{
				const char *dest = make_outname(wad_dir, target_wadname);
				struct stat st;
				if (stat(dest, &st) == 0 && S_ISREG(st.st_mode) && valid_wad(dest) == 0)
					unlink(dest);
			}
#endif
			if (getwad_version==1)
			{
				npages = npredef;
				spages = predef;
			}
			else
			{
				/* One ordered list. read_params appends the master
				   list after the extras, so a search stored as extra
				   would otherwise run before a directory stored as
				   master. Listings are collected first, searches after
				   them. Google is not in this list; it runs last. */
				static char *ordered[MAX_PREDEF];
				int k, nlist = 0;
				npages = 0;
				for (k=0; k<nextras; k++)
				{
					if (has_replaceable_param(extras[k]))
						continue;
					if (nlist < MAX_PREDEF)
						ordered[nlist++] = extras[k];
				}
				for (k=0; k<nextras; k++)
				{
					if (!has_replaceable_param(extras[k]))
						continue;
					if (nlist < MAX_PREDEF)
						ordered[nlist++] = extras[k];
				}
				npages = nlist;
				spages = ordered;
			}

			/* Directory listings first. A listing links the file by its
			   exact name, so it is a short fetch. A search page (%s) is
			   tried after every listing has missed: its filters are other
			   pages, and walking them first is what keeps a file that is
			   already in a directory from ever being reached. */
			for (i=0; i<npages; i++)
			{
				if (has_replaceable_param(spages[i]))
					continue;
				for (j=0; j<countof(tgt); j++)
					tgt[j] = NULL;

				tgt[0] = target_zipname;
				for (j=0; tgt[j]; j++)
				{
					strcpy(temp_spage, spages[i]);
					if (IS_FTP_URL(temp_spage) &&
					    temp_spage[strlen(temp_spage)-1]=='/' &&
					    !has_replaceable_param(temp_spage))
						strcat(temp_spage,"%s");
					sprintf(search_page, temp_spage, tgt[j]);
					try_page(gwp, search_page, 0);
					if (gwp->success || gwp->please_stop)
						goto GETOUT;
				}
			}

			for (i=0; i<npages; i++)
			{
				if (!has_replaceable_param(spages[i]))
					continue;
				for (j=0; j<countof(tgt); j++)
					tgt[j] = NULL;

				tgt[0] = target_zipname;
				if (has_replaceable_param(spages[i]))
				{
					switch (target_type)
					{
						case REQ_ZIP:
							break;
						case REQ_WAD:
							tgt[1] = target_wadname;
							break;
						case REQ_PK3:
							tgt[1] = target_pk3name;
							break;
						case REQ_PK7:
							tgt[1] = target_pk7name;
							break;
						case REQ_DEH:
							tgt[1] = target_dehname;
							break;
						case REQ_BEX:
							tgt[1] = target_bexname;
							break;
						case REQ_UNSPECIFIED:
							tgt[1] = target_wadname;
							tgt[2] = target_pk3name;
							tgt[3] = target_pk7name;
							//tgt[4] = target_dehname;
							//tgt[5] = target_bexname;
							break;
					}
				}

				for (j=0; tgt[j]; j++)
				{
					strcpy(temp_spage, spages[i]);
					if (IS_FTP_URL(temp_spage) &&
					    temp_spage[strlen(temp_spage)-1]=='/' &&
					    !has_replaceable_param(temp_spage))
						strcat(temp_spage,"%s");
					sprintf(search_page, temp_spage, tgt[j]);
					try_page(gwp, search_page, has_replaceable_param(spages[i]));
					if (gwp->success || gwp->please_stop)
						goto GETOUT;
				}
			}

			if (use_google)
			{
				for (j=0; j<countof(tgt); j++)
					tgt[j] = NULL;

				tgt[0] = target_zipname;
				switch (target_type)
				{
					case REQ_ZIP:
						break;
					case REQ_WAD:
						tgt[1] = target_wadname;
						break;
					case REQ_PK3:
						tgt[1] = target_pk3name;
						break;
					case REQ_PK7:
						tgt[1] = target_pk7name;
						break;
					case REQ_DEH:
						tgt[1] = target_dehname;
						break;
					case REQ_BEX:
						tgt[1] = target_bexname;
						break;
					case REQ_UNSPECIFIED:
						tgt[1] = target_wadname;
						tgt[2] = target_pk3name;
						tgt[3] = target_pk7name;
						//tgt[4] = target_dehname;
						//tgt[5] = target_bexname;
						break;
				}

				for (j=0; tgt[j]; j++)
				{
					sprintf(search_page,google_page, tgt[j] );
					if ( (tempname=new_tempfile()) == NULL )
					{
						log_out(gwp,"Cannot create temp file" EOL);
						goto GETOUT;
					}
					tp.first_bytes = TRUE;
					tp.gwp = gwp;
					tp.fd = -1;
					if ( (tp.f=fopen(tempname,WRITEBIN)) == NULL )
					{
						log_out(gwp,"Cannot open temp file" EOL);
						temp_remove(tempname);
						goto GETOUT;
					}
					SendMessage(gwp->hpb,PBM_SETPOS,0,0);
					iet = inet_fetch(search_page,page_transfer,transfer_reset,page_status,0,0,NULL,&tp,TRANSFER_LIMIT,NULL);
					if (fclose(tp.f))
						iet = INETERR_CANNOTREAD;
					if (gwp->please_stop)
					{
						temp_remove(tempname);
						goto GETOUT;
					}
					if (iet!=INETERR_NOERROR)
					{
						temp_remove(tempname);
						continue;
					}
					hrefs = find_hrefs(tempname,NULL,google_ignore);
					temp_remove(tempname);
					if (!hrefs) continue;
					for (i=0; hrefs[i]; i++)
					{
						/* A page found by the search engine is itself a search. */
						try_page(gwp, hrefs[i], 1);
						if (gwp->success || gwp->please_stop)
						{
							delete_hrefs(hrefs);
							goto GETOUT;
						}
					}
					delete_hrefs(hrefs);
				}
			}

			GETOUT:

			nwads++;
			if (gwp->success)
				nsuccess++;

			if (gwp->please_stop)
				break;
			else if (!gwp->success)
			{
				log_out(gwp, "No verified download from the configured sources." EOL);
				log_out(gwp, "NOT FOUND ");
				log_out(gwp, target_name(target_type));
				log_out(gwp, EOL);
			}
			log_out(gwp,EOL);
		}
	}
	gwp->success = (!gwp->please_stop && nwads==nsuccess);
	PostMessage(gwp->hdlg,WM_COMMAND,IDD_FINISHED,0);
}

#if _WIN32

static BOOL FAR WINAPI CheckWADName(HSRECORD *p)
{
	int   i;
	char  *s;
	static char *admissible =
		"abcdefghijklmnopqrstuvwxyz"
		"ABCDEFGHIJKLMNOPQRSTUVWXYZ"
		"0123456789-_";

	rtrim(p->fld[0].buf);
	ltrim(p->fld[0].buf);
	s = p->fld[0].buf;
	if (s[0]=='\0')
	{
		MessageBeep(0);
		return FALSE;
	}
	for (i=0; s[i]; i++)
	{
		if (!strchr(admissible,s[i]))
		{
			Msg(p->hwnd,"The WAD name can contain only alphanumeric characters, hyphens or underscores!");
			return FALSE;
		}
	}
	return TRUE;
}

INT_PTR CALLBACK GetWADProc(HWND hdlg, UINT msg, WPARAM wparam, LPARAM lparam)
{
	HWND                h;
	static getwad_parms gwp;
	static BOOL         first_time;

	switch(msg)
	{
		case WM_INITDIALOG:
			center_window(hdlg);
			gwp.hdlg = hdlg;
			gwp.hpb = GetDlgItem(hdlg,IDD_PB);
			gwp.hst = GetDlgItem(hdlg,IDD_ST);
			gwp.please_stop = FALSE;
			gwp.running = FALSE;
			gwp.success = FALSE;
			gwp.pargs = (char *) lparam;
			SendMessage(gwp.hpb,PBM_SETRANGE,0,MAKELPARAM(0,100));
			first_time = TRUE;
			return FALSE;

		case WM_PAINT:
			if (first_time)
			{
				PostMessage(hdlg,WM_COMMAND,IDD_STARTBACK,0);
				first_time = FALSE;
			}
			break;

		case WM_COMMAND:
			switch (GET_WM_COMMAND_ID(wparam,lparam))
			{
				case IDCANCEL:
					if (gwp.running)
					{
						SetDlgItemText(hdlg,IDCANCEL,"Canceling. Please wait...");
						gwp.please_stop = TRUE;
					}
					else EndDialog(hdlg,gwp.success);
					return TRUE;

				case IDD_STARTBACK:
					if (_beginthread(back_work,0,&gwp)==-1L)
					{
						Msg(hdlg,"Cannot start background thread!");
						PostMessage(hdlg,WM_COMMAND,IDCANCEL,0);
					}
					return TRUE;

				case IDD_FINISHED:
					h = GetDlgItem(hdlg,IDCANCEL);
					SetWindowText(h,"Close");
					EnableWindow(h,TRUE);
					gwp.running = FALSE;
					if (gwp.success && dont_wait_upon_success)
						PostMessage(hdlg,WM_COMMAND,IDCANCEL,0);
					return TRUE;
			}
			break;
	}
	return FALSE;
}

static int getwad_fetch_aux(HWND hwnd, LPCSTR cmdline, LPCSTR waddir, BOOL dont_wait,
		LPCSTR ini_name, LPCSTR ini_sec, int ver, LPCSTR server_search)
{
	int    rc;
	char   buf[256];

	if (ini_name && *ini_name)
		g_ini_name = ini_name;
	if (ini_sec  && *ini_sec )
		g_ini_section = ini_sec;
	g_server_search = server_search;
	getwad_version  = ver;
	if (!read_params(waddir,FALSE))
		return -1;

	if (cmdline==NULL || *cmdline=='\0')
	{
		HSRECORD   r;

		memset(buf,0,sizeof(buf));
		memset(&r,0,sizeof(r));
		r.hwnd           = hwnd;
		r.caption        = "Enter the desired WAD name";
		r.oklabel        = "OK";
		r.canlabel       = "Cancel";
		r.valfun         = (valfun_ptr) CheckWADName;
		r.nfields        = 1;
		r.fld[0].label   = "";
		r.fld[0].buf     = buf;
		r.fld[0].size    = MAX_WADNAME-4;
		r.fld[0].enabled = 1;
		if (!edit_record(hinst,"dlg1",&r))
			return 0;
		ltrim(buf);
		rtrim(buf);
		if (buf[0]=='\0')
			return 0;
	}
	else
	{
		strcpymax(buf,cmdline,sizeof(buf));
	}
	inet_init();
	InitCommonControls();
	dont_wait_upon_success = dont_wait;
	rc = (int) DialogBoxParam(hinst, "GETWAD", hwnd, GetWADProc, (LPARAM)buf);
	inet_done();
	return rc;
}

int WINAPI getwad_fetch(HWND hwnd,LPCSTR cmdline,LPCSTR waddir,BOOL dont_wait,
		LPCSTR ini_name, LPCSTR ini_sec)
{
	return getwad_fetch_aux(hwnd, cmdline, waddir, dont_wait, ini_name, ini_sec, 1, NULL);
}

int WINAPI getwad2_fetch(HWND hwnd,LPCSTR cmdline,LPCSTR waddir,BOOL dont_wait,
 		LPCSTR ini_name, LPCSTR ini_sec, LPCSTR server_search)
{
	return getwad_fetch_aux(hwnd, cmdline, waddir, dont_wait, ini_name, ini_sec, 2, server_search);
}

void WINAPI getwad_init(HINSTANCE hinstance)
{
	hinst = hinstance;
	npredef = nextras = 0;
	getwad_version = 1;
}

#if !GETWAD_STATIC

BOOL WINAPI _CRT_INIT(HINSTANCE,DWORD,LPVOID);

BOOL WINAPI DllEntryPoint(HINSTANCE hinstance,DWORD reason,LPVOID p)
{
	if (reason==DLL_PROCESS_ATTACH || reason==DLL_THREAD_ATTACH)
	{
		if(!_CRT_INIT(hinst,reason,p)) return FALSE;
	}
	if (reason==DLL_PROCESS_DETACH || reason==DLL_THREAD_DETACH)
	{
		if (!_CRT_INIT(hinst,reason,p)) return FALSE;
	}
	if (reason==DLL_PROCESS_ATTACH)
		getwad_init(hinstance);
	return TRUE;
}

#endif

#else    // !_WIN32

int getwad_fetch_aux(const char *cmdline,const char *waddir,const char *ini_name,
		const char *ini_sec, int ver, const char *server_search)
{
	getwad_parms    gwp;
	char            buf[8192];

	if (ini_name && *ini_name)
		g_ini_name = ini_name;
	if (ini_sec  && *ini_sec )
		g_ini_section = ini_sec;
	g_server_search = server_search;
	getwad_version = ver;

	if (waddir && strlen(waddir) >= MAX_PATH)
		return -1;
	if (!read_params(waddir,FALSE))
		return -1;
	if (!cmdline || *cmdline=='\0')
		return 0;
	if (!temp_begin())
	{
		fprintf(stderr,"getwad: cannot set up download staging in %s\n",wad_dir);
		return -1;
	}
	strcpymax(buf,cmdline,sizeof(buf));
	inet_init();
	memset(&gwp,0,sizeof(gwp));
	gwp.pargs = buf;
	back_work(&gwp);
	inet_done();
	temp_cleanup_all();
	close(g_temp_lock);
	g_temp_lock = -1;
	return gwp.success;
}

int getwad_fetch(const char *cmdline,const char *waddir,const char *ini_name,const char *ini_sec)
{
	return getwad_fetch_aux(cmdline,waddir,ini_name,ini_sec,1,NULL);
}

int getwad2_fetch(const char *cmdline,const char *waddir,const char *ini_name,
		const char *ini_sec, const char *server_search)
{
	return getwad_fetch_aux(cmdline,waddir,ini_name,ini_sec,2,server_search);
}

#endif
