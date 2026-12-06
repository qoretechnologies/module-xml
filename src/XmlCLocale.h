/* -*- mode: c++; indent-tabs-mode: nil -*- */
/*
    XmlCLocale.h

    Qore Programming Language

    Copyright 2026 Qore Technologies, s.r.o.

    This library is free software; you can redistribute it and/or
    modify it under the terms of the GNU Lesser General Public
    License as published by the Free Software Foundation; either
    version 2.1 of the License, or (at your option) any later version.

    This library is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
    Lesser General Public License for more details.

    You should have received a copy of the GNU Lesser General Public
    License along with this library; if not, write to the Free Software
    Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
 */

#ifndef _QORE_XMLCLOCALE_H

#define _QORE_XMLCLOCALE_H

#ifndef _WIN32
#include <locale.h>
#if defined(__APPLE__) && defined(__has_include)
#if __has_include(<xlocale.h>)
#include <xlocale.h>
#endif
#endif
#endif

//! Runs the code of its scope with the C locale in the calling thread (qore#8650)
/** libxml2 converts numbers to strings with the C library (XPath string(), concat(), ...), which writes the decimal
    point of the numeric locale: an embedding application or a native extension can set a locale whose decimal point
    is a comma with setlocale(), and then a string made of a number does not match its text in the document.  The
    locale of a thread (uselocale()) takes the place of the process locale for that thread only, so the process and
    its other threads are not changed, and the previous locale of the thread is restored when the object is deleted.

    The whole C locale is set (LC_ALL_MASK), not only LC_NUMERIC: a locale that changes LC_NUMERIC alone would have to
    be made from a copy of the thread's current locale (duplocale() and newlocale()) at every use, while the C locale
    is made once and kept for the life of the process.  The code in the scope uses no other category of the locale:
    libxml2 handles the characters of a document itself, without the C library's character classification.

    The class is compiled out on Windows (_WIN32), where the object does nothing.  Elsewhere, if the C locale cannot be
    made, the object does nothing either (as the code was before) and does not throw.
*/
class XmlCLocale {
public:
    DLLLOCAL XmlCLocale() noexcept {
#ifndef _WIN32
        locale_t c = getC();
        if (c) {
            previous = uselocale(c);
            active = previous != (locale_t)0;
        }
#endif
    }

    DLLLOCAL ~XmlCLocale() {
#ifndef _WIN32
        if (active) {
            uselocale(previous);
        }
#endif
    }

    XmlCLocale(const XmlCLocale&) = delete;
    XmlCLocale& operator=(const XmlCLocale&) = delete;

    //! returns true if the thread runs with the C locale
    DLLLOCAL bool isActive() const noexcept {
        return active;
    }

private:
#ifndef _WIN32
    //! the locale of the thread before this object
    locale_t previous = (locale_t)0;
#endif
    //! true if the locale of the thread was changed
    bool active = false;

#ifndef _WIN32
    //! returns the C locale, or null if it cannot be made
    DLLLOCAL static locale_t getC() noexcept {
        static locale_t c = newlocale(LC_ALL_MASK, "C", (locale_t)0);
        return c;
    }
#endif
};

#endif
